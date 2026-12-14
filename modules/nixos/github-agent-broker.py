"""The agents' GitHub App, as a proxy: agents call GitHub through it and never
hold its token.

Runs as its own user (`gh-broker`), the only one that can read the App's
private key. systemd hands it one listening Unix socket per account the App is
installed on (the socket's name is the account), owned by the operator and mode
0600. The agents' gh reaches it through `http_unix_socket` (gh then speaks
plain HTTP on the socket, `Host: api.github.com`) with a placeholder token.

For each request the broker:
  - allows only the routes agents use: reads of the account's allowed
    repositories (but not their administration: hooks, keys, collaborators,
    secrets) and organization, the writes listed in REPO_WRITES (and, on its
    account's socket alone, ACCOUNT_WRITES), GraphQL
    queries and the mutations in MUTATIONS, `/rate_limit` and search;
  - keeps the quota floors of the installation: below `reserve` left only
    writes go on, below `emergency` only a merge, a release or a production
    deploy. It counts from GitHub's own `x-ratelimit-*` answers, never raising
    a count within a reset window (answers can arrive out of order), less what
    requests in flight may spend (a GraphQL request is reserved
    GRAPHQL_RESERVE points until its answer says), and keeping the debit of
    a request whose answer carries no count (lost, or headerless): it may
    have spent. The GraphQL floor is best effort: GitHub reports a query's
    cost only after running it, so a GraphQL request can go past its
    reservation by what it really costs beyond GRAPHQL_RESERVE; within
    GRAPHQL_SERIAL_BAND points of the reserve floor GraphQL requests of every
    kind go one at a time, so a floor is passed by at most one query admitted
    inside the band, plus any already in flight when the count entered it.
    Without a readable count only a merge, a release or a production deploy
    goes on;
  - sends it with the installation's token, minted with the App's JWT for the
    account's allowed repositories only (so GraphQL and search reach no other
    private repository) and kept for its hour (re-minted with ten minutes
    left); downloads GitHub redirects to (logs, artifacts) are followed here,
    without the token.
Public repositories stay readable through GraphQL and search, as with any
GitHub token; the token cannot write to them.
`GET /health` with `Host: github-agent-broker` is answered by the broker
itself (200 when the key is readable) for the resolver's check.
Neither the key, the JWT nor a token is ever logged or answered. Every token is
minted with explicit permissions: an agents' token never carries the
organisation's self-hosted runner write, the runner wall's administration.
With a `pcPool` configuration, one more socket, `pc-pool`, serves the PC
registrar alone (`Pool`): the PC's runner registrations, minted here so the PC
holds no GitHub credential. With a `reviewer` configuration, one more,
`reviewer`, serves a second App, the reviewer (`Reviewer`): pull request
reviews alone, with that App's own key and tokens.

    github-agent-broker CONFIG.json            sockets from systemd (LISTEN_FDS)
    github-agent-broker CONFIG.json OWNER=PATH ...   binds the sockets itself (tests)
"""

import base64
import calendar
import http.client
import json
import os
import pwd
import re
import socket
import struct
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler
from socketserver import ThreadingMixIn, UnixStreamServer

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding

# A cached token is served only while it has more than this left, so a caller
# never receives one that expires during its command.
REFRESH_BEFORE = 600
USER_AGENT = "github-agent-broker"
PLACEHOLDER = "github-agent-broker"
# What a GraphQL request is reserved before its answer reports its cost: an estimate (GitHub charges at least one
# point, the agents' queries rarely more), not a bound; the GraphQL floor is best effort by one query's margin.
GRAPHQL_RESERVE = 10
# The largest chunked request body decoded (gh sends piped `--input -` chunked): far above a dispatch or a comment
# (GitHub caps one at 65,536 characters); a release asset is uploaded with a Content-Length, not held to it.
CHUNKED_MAX = 8 * 1024 * 1024
# Within this many points of the reserve floor (holds included), GraphQL requests of every kind go one at a time: a floor
# is passed by at most one query admitted inside the band (plus any admitted before the count entered it) beyond its
# reservation. A request waits up to `graphqlWait` seconds for its turn.
GRAPHQL_SERIAL_BAND = 200
HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade"}

# The writes agents make, under /repos/{account}/{repository}/, by method.
REPO_WRITES = {
    "POST": [
        r"pulls", r"pulls/\d+/(?:reviews|comments|requested_reviewers)", r"pulls/\d+/reviews/\d+/events",
        r"pulls/\d+/comments/\d+/replies", r"issues", r"issues/\d+/(?:comments|labels|assignees|reactions)",
        r"issues/comments/\d+/reactions", r"actions/workflows/[\w.-]+/dispatches",
        r"actions/runs/\d+/(?:rerun|rerun-failed-jobs|cancel)", r"actions/jobs/\d+/rerun", r"releases",
        r"releases/\d+/assets", r"git/(?:refs|blobs|trees|commits|tags)", r"dispatches", r"labels",
    ],
    "PATCH": [
        r"pulls/\d+", r"pulls/comments/\d+", r"issues/\d+", r"issues/comments/\d+", r"releases/\d+",
        r"git/refs/heads/(?!main$).+", r"labels/[^/]+",
    ],
    "PUT": [r"pulls/\d+/merge", r"pulls/\d+/update-branch", r"issues/\d+/labels", r"contents/.+"],
    "DELETE": [
        r"pulls/comments/\d+", r"issues/comments/\d+", r"issues/\d+/labels(?:/[^/]+)?", r"issues/\d+/assignees",
        r"pulls/\d+/requested_reviewers", r"git/refs/heads/(?!main$).+", r"actions/caches(?:/\d+)?",
    ],
}
# Writes allowed on one account's socket only (account in lower case), same layout as REPO_WRITES. tyrode-dev's review
# captures delete their run's artifact once downloaded (myParcelle scripts/review-remote.mjs).
ACCOUNT_WRITES = {"tyrode-dev": {"DELETE": [r"actions/artifacts/\d+"]}}
# Repository administration an installation token is never used to read, whatever the App's permissions.
REPO_ADMIN_READS = r"(?:hooks|keys|collaborators|invitations|actions/secrets|dependabot/secrets|codespaces/secrets|environments/[^/]+/secrets|actions/runners/(?:registration|remove)-token)(?:/.*)?"
# The emergency operations, the only calls the last `emergency` requests are kept for.
EMERGENCY_WRITES = [
    ("PUT", r"pulls/\d+/merge"),
    ("POST", r"actions/workflows/(?:deploy|release-fixture|release-record)\.yml/dispatches"),
    ("POST", r"releases"),
    ("POST", r"releases/\d+/assets"),
]
MUTATIONS = {
    "addComment", "updateIssueComment", "deleteIssueComment", "addPullRequestReview", "submitPullRequestReview",
    "addPullRequestReviewComment", "addPullRequestReviewThread", "resolveReviewThread", "unresolveReviewThread",
    "createPullRequest", "updatePullRequest", "closePullRequest", "reopenPullRequest", "markPullRequestReadyForReview",
    "convertPullRequestToDraft", "mergePullRequest", "enablePullRequestAutoMerge", "disablePullRequestAutoMerge",
    "enqueuePullRequest", "dequeuePullRequest", "updatePullRequestBranch", "requestReviews", "createIssue", "updateIssue",
    "closeIssue", "reopenIssue", "addLabelsToLabelable", "removeLabelsFromLabelable", "addAssigneesToAssignable",
    "removeAssigneesFromAssignable", "addReaction", "removeReaction", "minimizeComment", "unminimizeComment",
}
EMERGENCY_MUTATIONS = {"mergePullRequest", "markPullRequestReadyForReview", "enablePullRequestAutoMerge", "enqueuePullRequest"}
# The installation permission that manages the organisation's self-hosted runners and runner groups: the runner wall's
# administration. Only the PC registrar's token (`Pool`) carries its write; an agents' token reads at most.
RUNNERS = "organization_self_hosted_runners"
# The PC registrar's socket name (see `Pool`); never an account's.
POOL_SOCKET = "pc-pool"
# The reviewer App's socket name (see `Reviewer`); never an account's.
REVIEWER_SOCKET = "reviewer"
# Every reviewer token carries these and nothing else, whatever its installation holds (Contents write included).
REVIEWER_PERMISSIONS = {"metadata": "read", "pull_requests": "write"}
# The reviewer's routes, under /repos/{owner}/{repository}/, by method: a pull request and its reviews read, a review
# submitted. No other read, no other write.
REVIEWER_ROUTES = {"GET": r"pulls/\d+(?:/reviews(?:/\d+(?:/comments)?)?)?", "POST": r"pulls/\d+/reviews"}
REVIEW_EVENTS = ("APPROVE", "REQUEST_CHANGES", "COMMENT")


class _Refuse(urllib.request.HTTPRedirectHandler):
    """A redirect is an error: urllib would replay the JWT to its target."""

    def redirect_request(self, *_):
        return None


NO_REDIRECTS = urllib.request.build_opener(_Refuse)


class BrokerError(Exception):
    """A failure the caller is told about (never containing a credential)."""


def _b64(data: bytes) -> bytes:
    return base64.urlsafe_b64encode(data).rstrip(b"=")


class Broker:
    def __init__(self, config: dict, now=time.time):
        self.api = config["api"].rstrip("/")
        # An App ID is a number in the JWT, a Client ID a string.
        self.issuer = int(config["clientId"]) if config["clientId"].isdigit() else config["clientId"]
        self.key_file = config["keyFile"]
        # Account -> the repositories agents may use there (lower case).
        self.repositories = {owner.lower(): {name.lower() for name in names} for owner, names in config["owners"].items()}
        self.reserve = config["floor"]["reserve"]
        self.emergency = config["floor"]["emergency"]
        # Host -> where requests for it go (tests point them at a fake GitHub).
        self.upstreams = config.get("upstreams", {"api.github.com": "https://api.github.com", "uploads.github.com": "https://uploads.github.com"})
        self.download_hosts = config.get("downloadHosts", [".githubusercontent.com", ".blob.core.windows.net", "codeload.github.com"])
        self.download_schemes = config.get("downloadSchemes", ["https"])
        # (account, resource) -> [remaining GitHub last reported, its reset epoch, spendable by requests in flight].
        self.quota: dict[tuple[str, str], list[int]] = {}
        self.quota_lock = threading.Lock()
        # Account -> {repository ID: name} of its allowed repositories, for GitHub's /repositories/ID pagination links;
        # from each token GitHub mints (under self.lock).
        self.repository_ids: dict[str, dict[int, str]] = {}
        self.quota_changed = threading.Condition(self.quota_lock)
        self.graphql_wait = config.get("graphqlWait", 30)
        self.now = now
        self.lock = threading.Lock()
        # Account -> (installation ID, the permissions GitHub lists the installation holding).
        self.installations: dict[str, tuple[int, dict]] = {}
        # (account, scope) -> (token, expiry): `agents` for the agents' sockets, `pool` for the PC registrar's.
        self.tokens: dict[tuple[str, str], tuple[str, int]] = {}
        self.pool = Pool(self, config["pcPool"]) if config.get("pcPool") else None

    def jwt(self) -> str:
        # Read at each mint: a rotated key is used without a restart.
        try:
            with open(self.key_file, "rb") as handle:
                key = serialization.load_pem_private_key(handle.read(), password=None)
        except (OSError, ValueError, TypeError) as error:
            raise BrokerError(f"the App key cannot be used: {type(error).__name__}") from None
        issued = int(self.now())
        header = _b64(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
        # Backdated a minute against clock drift; GitHub refuses more than ten.
        claims = _b64(json.dumps({"iat": issued - 60, "exp": issued + 540, "iss": self.issuer}).encode())
        signature = key.sign(header + b"." + claims, padding.PKCS1v15(), hashes.SHA256())
        return (header + b"." + claims + b"." + _b64(signature)).decode()

    def _app_call(self, method: str, path: str, body: dict | None = None):
        request = urllib.request.Request(
            self.api + path,
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={
                "Accept": "application/vnd.github+json",
                "Authorization": f"Bearer {self.jwt()}",
                "User-Agent": USER_AGENT,
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        try:
            with NO_REDIRECTS.open(request, timeout=30) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            raise BrokerError(f"GitHub answered {error.code} to {method} {path}") from None
        except (urllib.error.URLError, OSError) as error:
            raise BrokerError(f"GitHub unreachable for {method} {path}: {type(error).__name__}") from None

    def _installation(self, owner: str) -> tuple[int, dict]:
        if owner not in self.installations:
            # The App's own requests (JWT) do not spend an installation's quota.
            for installation in self._app_call("GET", "/app/installations?per_page=100"):
                permissions = installation.get("permissions")
                # Account names are case-insensitive; the sockets use lower case.
                self.installations[installation["account"]["login"].lower()] = (
                    int(installation["id"]), permissions if isinstance(permissions, dict) else {})
            if owner not in self.installations:
                raise BrokerError(f"the App is not installed on {owner}")
        return self.installations[owner]

    def token(self, owner: str, scope: str = "agents") -> tuple[str, int]:
        """(token, expiry as epoch seconds) for `owner`. Each token is minted with explicit permissions: an agents' one
        never carries the organisation's self-hosted runner write (read at most), which only the PC registrar's `pool`
        token carries, alone and with no repository; a `reviewer` token carries REVIEWER_PERMISSIONS alone."""
        with self.lock:
            cached = self.tokens.get((owner, scope))
            if cached and cached[1] - self.now() > REFRESH_BEFORE:
                return cached
            installation, granted = self._installation(owner)
            if scope == "pool":
                permissions = {RUNNERS: "write"}
            elif scope == "reviewer":
                permissions = dict(REVIEWER_PERMISSIONS)
            else:
                permissions = {name: level for name, level in granted.items() if name != RUNNERS}
                if RUNNERS in granted:
                    permissions[RUNNERS] = "read"
                if not permissions:
                    raise BrokerError(f"GitHub listed no permission for the installation on {owner}")
            # Bound to the allowed repositories: the installation may reach more (the pool's token reads their metadata
            # at most: it holds no repository permission).
            body = {"repositories": sorted(self.repositories[owner]), "permissions": permissions}
            minted = self._app_call("POST", f"/app/installations/{installation}/access_tokens", body)
            expires = calendar.timegm(time.strptime(minted["expires_at"], "%Y-%m-%dT%H:%M:%SZ"))
            self.tokens[(owner, scope)] = (minted["token"], expires)
            if scope == "agents":
                # The repositories this token reaches, as GitHub lists them on the mint (by ID, for its /repositories/ID
                # pagination links): only allowed names, replaced at each mint so a renamed or moved one does not linger.
                self.repository_ids[owner] = {
                    int(entry["id"]): entry["name"].lower()
                    for entry in minted.get("repositories", [])
                    if isinstance(entry, dict) and str(entry.get("name", "")).lower() in self.repositories[owner]
                }
            label = {"pool": " PC registrar", "reviewer": " reviewer"}.get(scope, "")
            print(f"minted a{label} token for {owner}, expiring {minted['expires_at']}", flush=True)
            return minted["token"], expires


    def route(self, owner: str, method: str, host: str, target: str, body: bytes) -> tuple[str, str]:
        """(kind, resource) of a request on `owner`'s socket: kind is read, write, emergency or free. Raises Refused."""
        path = target.split("?", 1)[0]
        if host == "uploads.github.com":
            found = re.fullmatch(r"/repos/([^/]+)/([^/]+)/releases/\d+/assets", path)
            if method != "POST" or not found:
                raise Refused(403, "only release asset uploads go to uploads.github.com")
            self._repository(owner, *found.groups())
            return "emergency", "core"
        if host != "api.github.com":
            raise Refused(403, f"{host} is not GitHub's API")
        if path == "/rate_limit" and method == "GET":
            return "free", "core"
        if path == "/graphql" and method == "POST":
            fields = mutations(body)
            if fields is None:
                return "read", "graphql"
            unknown = sorted(set(fields) - MUTATIONS)
            if not fields or unknown:
                raise Refused(403, f"GraphQL mutation not allowed for agents: {', '.join(unknown) or 'unreadable'}")
            return ("emergency" if set(fields) <= EMERGENCY_MUTATIONS else "write"), "graphql"
        found = re.fullmatch(r"/repositories/([0-9]+)(/.*)?", path)
        if found:
            # GitHub's pagination links name a repository by its ID: a read of the same routes as /repos/OWNER/NAME.
            if method != "GET":
                raise Refused(403, f"{method} /repositories/... is not a route agents use")
            path = f"/repos/{owner}/{self._repository_name(owner, int(found.group(1)))}{found.group(2) or ''}"
        found = re.fullmatch(r"/repos/([^/]+)/([^/]+)(?:/(.*))?", path)
        if found:
            self._repository(owner, found.group(1), found.group(2))
            rest = found.group(3) or ""
            if method == "GET":
                if re.fullmatch(REPO_ADMIN_READS, rest):
                    raise Refused(403, f"{rest} is repository administration, not for agents")
                return "read", "core"
            allowed = REPO_WRITES.get(method, []) + ACCOUNT_WRITES.get(owner, {}).get(method, [])
            if not any(re.fullmatch(pattern, rest) for pattern in allowed):
                raise Refused(403, f"{method} {rest or '(repository)'} is not a write agents make")
            emergency = any(method == wanted and re.fullmatch(pattern, rest) for wanted, pattern in EMERGENCY_WRITES)
            return ("emergency" if emergency else "write"), "core"
        found = re.fullmatch(r"/orgs/([^/]+)(?:/.*)?", path)
        if found and method == "GET":
            if found.group(1).lower() != owner:
                raise Refused(403, f"{found.group(1)} is not this socket's account ({owner})")
            return "read", "core"
        if path.startswith("/search/") and method == "GET":
            return "read", "search"
        raise Refused(403, f"{method} {path} is not a route agents use")

    def _repository_name(self, owner: str, repository_id: int) -> str:
        """The allowed repository of `owner` with this ID; Refused for any other. The IDs come with the installation
        token GitHub mints for the allowed repositories (a JWT call, no installation quota spent)."""
        self.token(owner)
        ids = self.repository_ids.get(owner)
        if not ids:
            raise Refused(503, "GitHub listed no repository with the installation token; retry after the next one")
        name = ids.get(repository_id)
        if name is None:
            raise Refused(403, f"repository {repository_id} is not among the agents' repositories")
        return name

    def _repository(self, owner: str, account: str, name: str) -> None:
        if account.lower() != owner:
            raise Refused(403, f"{account} is not this socket's account ({owner})")
        if name.lower() not in self.repositories[owner]:
            raise Refused(403, f"{account}/{name} is not among the agents' repositories")

    def admit(self, owner: str, kind: str, resource: str) -> int:
        """Keeps the floors of `resource` (core and GraphQL): what the request may spend, held until `release`. Raises Refused below them."""
        if kind == "free" or resource not in ("core", "graphql"):
            return 0
        cost = GRAPHQL_RESERVE if resource == "graphql" else 1
        with self.quota_lock:
            state = self.quota.get((owner, resource))
            if state is None or state[1] <= self.now():
                state = self._rate(owner, resource)
            if state is None:
                if kind != "emergency":
                    raise Refused(503, "the installation's quota cannot be read, so the call cannot be checked against the floor; only a merge, a release or a production deploy goes on")
                return 0
            if resource == "graphql":
                # A query's real cost is known only from its answer: near the highest floor, every kind alike, one at a
                # time (one shared decision, so a read and a write never run side by side there).
                deadline = time.monotonic() + self.graphql_wait
                while state[2] > 0 and state[0] - state[2] - cost < self.reserve + GRAPHQL_SERIAL_BAND:
                    left = deadline - time.monotonic()
                    if left <= 0 or not self.quota_changed.wait(left):
                        raise Refused(429, f"{state[0] - state[2]} graphql points left this hour, within {GRAPHQL_SERIAL_BAND} of the floor: one GraphQL request at a time, and another is still running", state[1])
                    state = self.quota[(owner, resource)]
            left = state[0] - state[2] - cost
            if left < self.emergency and kind != "emergency":
                raise Refused(429, f"{state[0] - state[2]} {resource} requests left this hour; the last {self.emergency} are kept for merge, release and production deploy", state[1])
            if left < self.reserve and kind == "read":
                raise Refused(429, f"{state[0] - state[2]} {resource} requests left this hour; below {self.reserve} only writes go on", state[1])
            state[2] += cost
            return cost

    def release(self, owner: str, resource: str, cost: int, counted: bool) -> None:
        """The request is over. `counted`: its answer carried GitHub's count of `resource`, which holds what it spent.
        Otherwise (no answer, a lost connection, no usable header) it may have spent: the debit stays in the count."""
        if cost:
            with self.quota_lock:
                state = self.quota.get((owner, resource))
                if state:
                    state[2] = max(0, state[2] - cost)
                    if not counted:
                        state[0] -= cost
                self.quota_changed.notify_all()

    def _rate(self, owner: str, resource: str):
        """Asks GitHub (free of quota) for the installation's remaining calls; None if it cannot be read. Called under quota_lock."""
        try:
            response, connection = self.send(owner, "GET", "api.github.com", "/rate_limit", {}, b"")
            try:
                if response.status != 200:
                    return None
                resources = json.loads(response.read())["resources"]
            finally:
                connection.close()
            for name in ("core", "graphql"):
                self._record(owner, name, int(resources[name]["remaining"]), int(resources[name]["reset"]))
            return self.quota[(owner, resource)]
        except (BrokerError, OSError, ValueError, KeyError, TypeError):
            return None

    def _record(self, owner: str, resource: str, remaining: int, reset: int) -> None:
        """GitHub's count: a later window replaces the count, the same window only lowers it (answers arrive out of order)."""
        state = self.quota.get((owner, resource))
        if state is None or reset > state[1]:
            self.quota[(owner, resource)] = [remaining, reset, state[2] if state else 0]
        elif reset == state[1]:
            state[0] = min(state[0], remaining)

    def observe(self, owner: str, headers) -> str | None:
        """GitHub's own count, from an answer's x-ratelimit-* headers: the resource it counted, if any."""
        resource, remaining, reset = (headers.get(f"x-ratelimit-{name}") for name in ("resource", "remaining", "reset"))
        if resource in ("core", "graphql") and remaining and reset and remaining.isdigit() and reset.isdigit():
            with self.quota_lock:
                self._record(owner, resource, int(remaining), int(reset))
            return resource
        return None

    def send(self, owner: str, method: str, host: str, target: str, headers: dict, body: bytes, scope: str = "agents"):
        """The request upstream with the installation's token of `scope`: (response, connection)."""
        token, _ = self.token(owner, scope)
        return self._open(self.upstreams[host], method, target, {**headers, "Authorization": f"token {token}"}, body)

    def _open(self, base: str, method: str, target: str, headers: dict, body: bytes):
        url = urllib.parse.urlsplit(base)
        kind = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
        connection = kind(url.netloc, timeout=120)
        connection.request(method, target, body=body or None, headers={**headers, "Host": url.netloc, "User-Agent": headers.get("User-Agent", USER_AGENT)})
        return connection.getresponse(), connection

    def download(self, location: str):
        """A redirect to GitHub's storage (a log, an artifact), fetched without the token; None if it is no such place."""
        url = urllib.parse.urlsplit(location)
        host = url.hostname or ""
        if url.scheme not in self.download_schemes or url.username or url.password:
            return None
        if not any(host == wanted.lstrip(".") or (wanted.startswith(".") and host.endswith(wanted)) for wanted in self.download_hosts):
            return None
        target = url.path + (f"?{url.query}" if url.query else "")
        return self._open(f"{url.scheme}://{url.netloc}", "GET", target, {}, b"")


class Pool:
    """The PC registrar's four operations on the `pc-pool` socket, which only the registrar's account reaches (systemd
    makes it its own, 0600, and the broker checks the caller's UID itself). The PC holds no GitHub credential: dev-01's
    forced SSH command (wsl-pc-registrar) turns its verbs into these requests, and the broker does the rest with a
    token that carries the organisation's self-hosted runner write and nothing else:
      - POST /mint {"name": NAME}: a JIT configuration of a runner named NAME (`wsl-merge-<slot>-<uuid>`) in the PC's
        group with the PC's labels, both from this configuration, only once GitHub has just shown that group still
        confined as the runner wall needs (`confined`); the answer is the runner's ID and its configuration, nothing else;
      - GET /runners[?name=NAME]: the group's runners, read whole (every page, or refused), optionally one name's;
      - DELETE /runners/ID and PUT /runners/ID/drain: only a runner that group's inventory lists under a PC name; any
        other ID is answered 404, untouched.
    At most `requestsPerHour` requests an hour. Calls are kept like an emergency's (served past the quota floors): a
    release's proof needs the PC's shards. Nothing logged names a body, a JIT configuration or a token."""

    NAME = r"wsl-merge-[1-4]-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    PAGES = 10

    def __init__(self, broker: "Broker", config: dict):
        self.broker = broker
        self.owner = config["owner"].lower()
        self.group = int(config["group"])
        self.repository_id = int(config["repositoryId"])
        self.workflow = config["workflow"]
        self.labels = list(config["labels"])
        # The registrar's account, as the system knows it now: its UID is not fixed.
        self.caller = pwd.getpwnam(config["callerUser"]).pw_uid
        self.per_hour = int(config["requestsPerHour"])
        self.recent: list[float] = []
        self.recent_lock = threading.Lock()
        if self.group <= 1:
            raise SystemExit("github-agent-broker: the PC pool needs its own runner group (not the default one)")

    def admit(self) -> None:
        with self.recent_lock:
            now = self.broker.now()
            self.recent = [at for at in self.recent if now - at < 3600]
            if len(self.recent) >= self.per_hour:
                raise Refused(429, f"the PC registrar made {self.per_hour} requests in the last hour")
            self.recent.append(now)

    def call(self, method: str, path: str, body: dict | None = None):
        """(status, parsed answer or None) of one request to GitHub with the pool's token."""
        cost = self.broker.admit(self.owner, "emergency", "core")
        data = b"" if body is None else json.dumps(body).encode()
        headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}
        if data:
            headers |= {"Content-Type": "application/json", "Content-Length": str(len(data))}
        try:
            response, connection = self.broker.send(self.owner, method, "api.github.com", path, headers, data, "pool")
        except (BrokerError, OSError, http.client.HTTPException) as error:
            self.broker.release(self.owner, "core", cost, False)
            if isinstance(error, BrokerError):
                raise
            raise BrokerError(f"GitHub unreachable for {method} {path.split('?', 1)[0]}") from None
        try:
            self.broker.release(self.owner, "core", cost, self.broker.observe(self.owner, response.headers) == "core")
            raw = response.read()
        finally:
            connection.close()
        try:
            return response.status, json.loads(raw) if raw else None
        except ValueError:
            return response.status, None

    def read(self, path: str):
        status, answer = self.call("GET", path)
        if status != 200 or not isinstance(answer, dict):
            raise BrokerError(f"GitHub answered {status} to GET {path.split('?', 1)[0]}")
        return answer

    def inventory(self) -> list[dict]:
        """The group's runners, every page of them, or BrokerError."""
        runners: list[dict] = []
        for page in range(1, self.PAGES + 1):
            answer = self.read(f"/orgs/{self.owner}/actions/runner-groups/{self.group}/runners?per_page=100&page={page}")
            listed, total = answer.get("runners"), answer.get("total_count")
            if not isinstance(listed, list) or type(total) is not int or not all(isinstance(entry, dict) for entry in listed):
                raise BrokerError("the group's runner inventory is malformed")
            runners += listed
            if len(runners) >= total or not listed:
                if len(runners) != total:
                    raise BrokerError("the group's runner inventory changed while it was read")
                return runners
        raise BrokerError("the group's runner inventory exceeds its page limit")

    def confined(self) -> bool:
        """Whether GitHub shows the group, now, as the runner wall needs it: not the default group, its workflow access
        restricted to exactly the pool workflow at main, open to myParcelle alone and to no public repository."""
        group = self.read(f"/orgs/{self.owner}/actions/runner-groups/{self.group}")
        repositories = self.read(f"/orgs/{self.owner}/actions/runner-groups/{self.group}/repositories?per_page=100")
        listed = repositories.get("repositories")
        return (
            group.get("id") == self.group and group.get("default") is False and group.get("visibility") == "selected"
            and group.get("allows_public_repositories") is False and group.get("restricted_to_workflows") is True
            and group.get("selected_workflows") == [self.workflow]
            and repositories.get("total_count") == 1 and isinstance(listed, list) and len(listed) == 1
            and isinstance(listed[0], dict) and listed[0].get("id") == self.repository_id
        )

    def member(self, runner_id: int) -> dict | None:
        """The group's runner with this ID under a PC name, from the group's own inventory; None otherwise."""
        return next((entry for entry in self.inventory()
                     if entry.get("id") == runner_id and re.fullmatch(self.NAME, str(entry.get("name", "")))), None)

    def handle(self, method: str, target: str, body: bytes) -> tuple[int, dict]:
        """(status, answer) of one registrar request. Raises Refused or BrokerError."""
        path, _, query = target.partition("?")
        self.admit()
        if method == "POST" and path == "/mint" and not query:
            try:
                request = json.loads(body)
            except ValueError:
                raise Refused(400, "the mint request is not JSON") from None
            if not isinstance(request, dict) or set(request) != {"name"} or not re.fullmatch(self.NAME, str(request["name"])):
                raise Refused(400, "a mint names exactly one PC runner name and nothing else")
            if not self.confined():
                raise Refused(409, f"GitHub does not show group {self.group} confined to the pool workflow; no registration")
            status, answer = self.call("POST", f"/orgs/{self.owner}/actions/runners/generate-jitconfig", {
                "name": request["name"], "runner_group_id": self.group, "labels": self.labels, "work_folder": "_work"})
            runner = (answer or {}).get("runner") if isinstance(answer, dict) else None
            config = answer.get("encoded_jit_config") if isinstance(answer, dict) else None
            if status != 201 or not isinstance(runner, dict) or type(runner.get("id")) is not int or not isinstance(config, str):
                raise BrokerError(f"GitHub answered {status} to the JIT registration")
            print(f"pc-pool: registered {request['name']} as runner {runner['id']}", flush=True)
            return 201, {"runner": {"id": runner["id"]}, "encoded_jit_config": config}
        if method == "GET" and path == "/runners":
            wanted = urllib.parse.parse_qs(query, keep_blank_values=True)
            if set(wanted) - {"name"} or len(wanted.get("name", [])) > 1 or not all(re.fullmatch(self.NAME, n) for n in wanted.get("name", [])):
                raise Refused(400, "the runner list takes at most one PC runner name")
            runners = [
                {key: entry.get(key) for key in ("id", "name", "status", "busy", "labels")}
                for entry in self.inventory() if not wanted or entry.get("name") == wanted["name"][0]
            ]
            return 200, {"total_count": len(runners), "runners": runners}
        found = re.fullmatch(r"/runners/([1-9][0-9]{0,15})(/drain)?", path)
        if found and not query and ((method == "DELETE" and not found[2]) or (method == "PUT" and found[2])):
            runner_id = int(found[1])
            if self.member(runner_id) is None:
                return 404, {"message": "no PC runner with this ID in the pool's group"}
            if method == "DELETE":
                status, _ = self.call("DELETE", f"/orgs/{self.owner}/actions/runners/{runner_id}")
            else:
                status, _ = self.call("PUT", f"/orgs/{self.owner}/actions/runners/{runner_id}/labels", {"labels": ["wsl-ci-draining"]})
            print(f"pc-pool: {'deleted' if method == 'DELETE' else 'drained'} runner {runner_id}: HTTP {status}", flush=True)
            return status, {"status": status}
        raise Refused(403, f"{method} {path} is not a PC registrar operation")


class Reviewer(Broker):
    """The reviewer App (`myparcelle-reviewer`) on the `reviewer` socket: another App than the agents' one, with its
    own key, issuer, installation and tokens, so its approval is a review by an identity other than the branch
    writer's. Its installation holds Contents write (an App's approval counts toward a required review only so), but
    every token minted here carries REVIEWER_PERMISSIONS alone, for its one repository, and the socket allows only
    REVIEWER_ROUTES: a review bound to the exact head examined, never a merge, a push, a dismissal or a comment
    elsewhere. Only `callerUser`'s processes are served, whatever the socket's mode says. Without its App ID the
    broker does not start; without its key every call is refused, never sent with the agents' App."""

    def __init__(self, config: dict, now=time.time):
        reviewer = config["reviewer"]
        if not re.fullmatch(r"[1-9][0-9]*", str(reviewer.get("appId") or "")):
            raise SystemExit("github-agent-broker: the reviewer App's ID is not set")
        self.account = reviewer["owner"].lower()
        super().__init__({**config, "clientId": str(reviewer["appId"]), "keyFile": reviewer["keyFile"],
                          "owners": {self.account: [reviewer["repository"]]}, "pcPool": None}, now)
        self.caller = pwd.getpwnam(reviewer["callerUser"]).pw_uid

    def send(self, owner: str, method: str, host: str, target: str, headers: dict, body: bytes, scope: str = "reviewer"):
        return super().send(owner, method, host, target, headers, body, "reviewer")

    def route(self, owner: str, method: str, host: str, target: str, body: bytes) -> tuple[str, str]:
        path = target.split("?", 1)[0]
        if host != "api.github.com":
            raise Refused(403, f"{host} is not GitHub's API")
        if path == "/rate_limit" and method == "GET":
            return "free", "core"
        found = re.fullmatch(r"/repos/([^/]+)/([^/]+)/(.*)", path)
        if not found or not re.fullmatch(REVIEWER_ROUTES.get(method, r"(?!)"), found.group(3)):
            raise Refused(403, f"{method} {path} is not a reviewer route: it reads a pull request and its reviews and submits a review, nothing else")
        self._repository(owner, found.group(1), found.group(2))
        if method == "GET":
            return "read", "core"
        try:
            review = json.loads(body or b"null")
        except ValueError:
            review = None
        # Bound to the head examined: GitHub would otherwise bind a review without `commit_id` to the head now, which
        # may have been pushed since. One call submits it; no pending review is left to edit.
        if (not isinstance(review, dict) or review.get("event") not in REVIEW_EVENTS
                or not isinstance(review.get("commit_id"), str) or not re.fullmatch(r"[0-9a-f]{40}", review["commit_id"])):
            raise Refused(400, f"a review names its event ({', '.join(REVIEW_EVENTS)}) and the full SHA of the head it examined (commit_id)")
        return "write", "core"


def mutations(body: bytes):
    """The top-level fields of a GraphQL request's mutation, or None for a query. Refuses what it cannot read."""
    try:
        query = json.loads(body or b"{}").get("query", "")
    except (ValueError, AttributeError):
        raise Refused(400, "GraphQL request body is not JSON") from None
    if not isinstance(query, str):
        raise Refused(400, "GraphQL query is not a string")
    # Strings and comments first: a mutation's name inside one is no operation.
    text = re.sub(r'"""[\s\S]*?"""|"(?:[^"\\\n]|\\.)*"|#[^\n]*', " ", query)
    tokens = re.findall(r"[A-Za-z_][A-Za-z0-9_]*|\.\.\.|[{}()\[\]:]", text)
    fields: list[str] | None = None
    braces = parens = 0
    operation = None
    for index, token in enumerate(tokens):
        if token == "(":
            parens += 1
        elif token == ")":
            parens -= 1
        elif parens:
            continue
        elif token == "{":
            if braces == 0 and operation is None:
                operation = "query"
            braces += 1
        elif token == "}":
            braces -= 1
            if braces == 0:
                operation = None
        elif braces == 0 and token in ("query", "mutation", "subscription", "fragment"):
            operation = token
        elif braces == 1 and operation in ("mutation", "subscription"):
            if token == "...":
                raise Refused(403, "GraphQL mutation with a fragment spread is not allowed for agents")
            following = tokens[index + 1] if index + 1 < len(tokens) else ""
            if following != ":" and re.fullmatch(r"[A-Za-z_]\w*", token):
                fields = (fields or []) + [token if operation == "mutation" else "subscription"]
    return fields


class Refused(Exception):
    def __init__(self, status: int, reason: str, reset: int | None = None):
        super().__init__(reason)
        self.status, self.reason, self.reset = status, reason, reset


class Server(ThreadingMixIn, UnixStreamServer):
    daemon_threads = True

    def __init__(self, listener: socket.socket, broker: Broker, name: str, owner: str | None = None):
        super().__init__("", Handler, bind_and_activate=False)
        self.socket.close()
        self.socket = listener
        self.broker = broker
        # The socket's name (logs, and which socket it is) and the account its requests are for.
        self.name = name
        self.owner = owner or name


class Handler(BaseHTTPRequestHandler):
    server: Server
    protocol_version = "HTTP/1.1"

    def _send(self, status: int, body: str, headers: dict[str, str] | None = None) -> None:
        data = body.encode()
        self.send_response(status)
        headers = {"Content-Type": "application/json; charset=utf-8", **(headers or {})}
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def _refuse(self, refused: Refused) -> None:
        print(f"{self.server.name}: refused {self.command} {self.path.split('?', 1)[0]}: {refused.reason}", file=sys.stderr, flush=True)
        body = json.dumps({"message": f"github-agent-broker: refused: {refused.reason}"}) + "\n"
        headers = {}
        if refused.reset:
            headers["X-RateLimit-Reset"] = str(refused.reset)
        self._send(refused.status, body, headers)

    def _body(self) -> bytes:
        """The request body: by Content-Length, or decoded from chunked transfer (gh sends piped `--input -` so), at most
        CHUNKED_MAX bytes. Raises Refused, before anything goes upstream, for any framing that is not exactly that."""
        encodings = self.headers.get_all("Transfer-Encoding") or []
        lengths = self.headers.get_all("Content-Length") or []
        if encodings and lengths:
            raise Refused(400, "a request with both Content-Length and Transfer-Encoding is refused")
        if not encodings:
            if len(lengths) > 1 or (lengths and not re.fullmatch(r"[0-9]{1,15}", lengths[0].strip())):
                raise Refused(400, "Content-Length must be one decimal number")
            length = int(lengths[0]) if lengths else 0
            body = self.rfile.read(length)
            if len(body) != length:
                raise Refused(400, "the request body is shorter than its Content-Length")
            return body
        if len(encodings) != 1 or encodings[0].strip().lower() != "chunked":
            raise Refused(501, "only one Transfer-Encoding, chunked, is supported")

        def line(limit: int) -> bytes:
            read = self.rfile.readline(limit + 1)
            if len(read) > limit or not read.endswith(b"\r\n"):
                raise Refused(400, "malformed chunked request body (a line without CRLF, overlong or cut short)")
            return read[:-2]

        body = bytearray()
        while True:
            size = line(1024).split(b";", 1)[0].strip()
            if not re.fullmatch(rb"[0-9A-Fa-f]{1,8}", size):
                raise Refused(400, "malformed chunked request body (chunk size)")
            length = int(size, 16)
            if length == 0:
                break
            if len(body) + length > CHUNKED_MAX:
                raise Refused(413, f"chunked request body over {CHUNKED_MAX} bytes")
            chunk = self.rfile.read(length)
            if len(chunk) != length or self.rfile.read(2) != b"\r\n":
                raise Refused(400, "malformed chunked request body (chunk cut short or not followed by CRLF)")
            body += chunk
        # Trailers, each a header field (a token name, then a value without controls but HTAB), up to an actual blank
        # line; not forwarded.
        for _ in range(65):
            trailer = line(8192)
            if not trailer:
                return bytes(body)
            if not re.fullmatch(rb"[!#$%&'*+.^_`|~0-9A-Za-z-]+:[\t\x20-\x7e\x80-\xff]*", trailer):
                raise Refused(400, "malformed chunked request body (trailer)")
        raise Refused(400, "more than 64 trailers in a chunked request body")

    def _peer(self) -> int:
        """The caller's UID, from the kernel."""
        return struct.unpack("3i", self.request.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))[1]

    def _pool(self, pool: "Pool", body: bytes) -> None:
        """A PC registrar request (see `Pool`), from the registrar's UID alone, whatever the socket's mode says."""
        uid = self._peer()
        try:
            if uid != pool.caller:
                raise Refused(403, f"UID {uid} is not the PC registrar's")
            status, answer = pool.handle(self.command, self.path, body)
        except Refused as refused:
            self._refuse(refused)
            return
        except (BrokerError, OSError, http.client.HTTPException) as error:
            reason = str(error) if isinstance(error, BrokerError) else f"GitHub unreachable: {type(error).__name__}"
            print(f"{POOL_SOCKET}: {reason}", file=sys.stderr, flush=True)
            self._send(502, json.dumps({"message": f"github-agent-broker: {reason}"}) + "\n")
            return
        self._send(status, json.dumps(answer) + "\n")

    def _proxy(self) -> None:
        broker, owner = self.server.broker, self.server.owner
        self.close_connection = True
        try:
            body = self._body()
        except Refused as refused:
            self._refuse(refused)
            return
        if self.server.name == POOL_SOCKET:
            self._pool(broker.pool, body)
            return
        if isinstance(broker, Reviewer) and (uid := self._peer()) != broker.caller:
            self._refuse(Refused(403, f"UID {uid} is not the reviewer's caller"))
            return
        host = (self.headers.get("Host") or "").split(":", 1)[0].lower()
        if host == PLACEHOLDER and self.path == "/health" and self.command == "GET":
            # The resolver's check, answered here: nothing goes to GitHub.
            usable = os.access(broker.key_file, os.R_OK)
            self._send(200 if usable else 503, json.dumps({"ok": usable}) + "\n")
            return
        resource, cost = "core", 0
        try:
            kind, resource = broker.route(owner, self.command, host, self.path, body)
            cost = broker.admit(owner, kind, resource)
            headers = {name: value for name, value in self.headers.items() if name.lower() not in HOP_BY_HOP | {"authorization", "host", "content-length", "expect"}}
            if body:
                headers["Content-Length"] = str(len(body))
            response, connection = broker.send(owner, self.command, host, self.path, headers, body)
        except Refused as refused:
            self._refuse(refused)
            return
        except (BrokerError, OSError, http.client.HTTPException) as error:
            reason = str(error) if isinstance(error, BrokerError) else f"GitHub unreachable: {type(error).__name__}"
            print(f"{self.server.name}: {reason}", file=sys.stderr, flush=True)
            broker.release(owner, resource, cost, False)
            self._send(502, json.dumps({"message": f"github-agent-broker: {reason}"}) + "\n")
            return
        try:
            broker.release(owner, resource, cost, broker.observe(owner, response.headers) == resource)
            location = response.headers.get("Location", "")
            if self.command == "GET" and response.status in (301, 302, 303, 307, 308) and location:
                followed = None
                try:
                    followed = broker.download(urllib.parse.urljoin(broker.upstreams[host] + "/", location))
                except (OSError, http.client.HTTPException) as error:
                    self._send(502, json.dumps({"message": f"github-agent-broker: download failed: {type(error).__name__}"}) + "\n")
                    return
                if followed is not None:
                    connection.close()
                    response, connection = followed
            self.send_response(response.status, response.reason)
            for name, value in response.headers.items():
                if name.lower() not in HOP_BY_HOP:
                    self.send_header(name, value)
            self.send_header("Connection", "close")
            self.end_headers()
            while chunk := response.read(65536):
                self.wfile.write(chunk)
        finally:
            connection.close()

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = _proxy

    def log_message(self, format: str, *args) -> None:  # noqa: A002 (http.server's name)
        pass  # mints and refusals are logged by the broker; allowed requests are not


def listeners(arguments: list[str]) -> dict[str, socket.socket]:
    if arguments:
        bound = {}
        for argument in arguments:
            owner, path = argument.split("=", 1)
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(path)
            listener.listen()
            bound[owner] = listener
        return bound
    if os.environ.get("LISTEN_PID") != str(os.getpid()):
        raise SystemExit("github-agent-broker: no sockets from systemd (LISTEN_PID) and none named")
    names = os.environ["LISTEN_FDNAMES"].split(":")
    return {name: socket.socket(fileno=3 + index) for index, name in enumerate(names)}


def main() -> None:
    with open(sys.argv[1]) as handle:
        config = json.load(handle)
    broker = Broker(config)
    reviewer = Reviewer(config) if config.get("reviewer") else None
    sockets = listeners(sys.argv[2:])
    unknown = set(sockets) - set(config["owners"]) - ({POOL_SOCKET} if broker.pool else set()) - ({REVIEWER_SOCKET} if reviewer else set())
    if unknown:
        raise SystemExit(f"github-agent-broker: sockets for unconfigured accounts: {sorted(unknown)}")
    servers = [Server(listener, reviewer, name, reviewer.account) if reviewer and name == REVIEWER_SOCKET else Server(listener, broker, name)
               for name, listener in sockets.items()]
    for server in servers[1:]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    servers[0].serve_forever()


if __name__ == "__main__":
    main()
