"""The CI hosts' registrar sockets of the GitHub broker (`Registrar`, github-registrar-broker.nix) against a fake GitHub
(github-registrar-broker-fake.py): a name pinned to its caller's host with the labels of its slot and set taken from the
broker's configuration alone; every verb refused for another host's name and answered 404, untouched, for another host's
runner ID; no registration unless the group is still confined to myParcelle (read again after 60 s); the hourly cap; the
caller's UID; a token with the organisation's runner write alone; nothing secret logged.

    python3 github-registrar-broker-test.py BROKER.py FAKE.py
"""

import http.client
import importlib.util
import json
import os
import pwd
import socket
import subprocess
import sys
import tempfile
import time

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

BROKER, FAKE = sys.argv[1], sys.argv[2]


def load(name: str, path: str):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


fake = load("fake", FAKE)
state = fake.state
key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
state.public_key = key.public_key()
ME = pwd.getpwuid(os.getuid()).pw_name
JIT = "SklUQ09ORklH"
EPOCH = 1797521133

NORMAL = ["self-hosted", "linux", "x64", "ci-01", "ci-01-heavy", "ci-01-small", "ci-shared", "ci-01-host"]
LABELS = {
    "1": NORMAL + ["ci-compare"],
    "2": NORMAL + ["ci-compare"],
    "3": NORMAL,
    "5": ["self-hosted", "linux", "x64", "ci-01-light", "ci-01-host"],
    "6": ["self-hosted", "linux", "x64", "ci-untrusted-light"],
}
RELEASE_FIRST = {"slots": [1, 2, 3], "labels": ["self-hosted", "linux", "x64", "ci-shared", "ci-release-first"]}


def registrar(host: str, caller: str = ME, per_hour: int = 600, confined_for: int = 60) -> dict:
    return {"socket": f"registrar-{host}", "host": host, "owner": "tyrode-dev", "group": "ci-hosts",
            "repositoryId": fake.MYPARCELLE, "callerUser": caller, "requestsPerHour": per_hour, "confinedFor": confined_for,
            "slots": LABELS, "releaseFirst": RELEASE_FIRST}


def config_of(base: str, key_file: str, registrars: list[dict]) -> dict:
    return {"api": base, "clientId": fake.APP_ID, "keyFile": key_file, "owners": {"tyrode-dev": ["myparcelle"]},
            "floor": {"reserve": 500, "emergency": 100}, "agentSockets": False, "registrars": registrars,
            "upstreams": {"api.github.com": base}}


def call(sock: str, method: str, path: str, body=None) -> tuple[int, dict | None]:
    connection = http.client.HTTPConnection("broker", timeout=30)
    connection.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.sock.connect(sock)
    data = None if body is None else json.dumps(body).encode()
    connection.request(method, path, body=data, headers={"Host": "github-agent-broker", **({"Content-Type": "application/json"} if data else {})})
    response = connection.getresponse()
    raw = response.read().decode()
    connection.close()
    return response.status, json.loads(raw) if raw.strip() else None


def sent() -> list[tuple[str, str]]:
    """What reached GitHub, without the free quota reads."""
    return [(entry["method"], entry["path"]) for entry in state.requests if not entry["path"].startswith(("/app/", "/rate_limit"))]


def start(work: str, base: str, key_file: str, registrars: list[dict], tag: str):
    config = os.path.join(work, f"{tag}.json")
    with open(config, "w") as handle:
        json.dump(config_of(base, key_file, registrars), handle)
    socks = {entry["socket"]: os.path.join(work, f"{tag}-{entry['socket']}.sock") for entry in registrars}
    log = open(os.path.join(work, f"{tag}.log"), "w+")
    process = subprocess.Popen([sys.executable, BROKER, config, *[f"{name}={path}" for name, path in socks.items()]],
                               stdout=log, stderr=subprocess.STDOUT)
    for _ in range(100):
        if all(os.path.exists(path) for path in socks.values()):
            break
        time.sleep(0.05)
    return process, socks, log


def stop(process) -> None:
    process.terminate()
    process.wait(timeout=10)


def seed() -> None:
    # A new world, but the tokens a running broker holds stay good.
    minted, serial = state.minted, state.serial
    state.reset()
    state.minted, state.serial = minted, serial
    group = fake.CONFINED["id"]

    def runner(runner_id: int, name: str, in_group: int = group) -> dict:
        return {"id": runner_id, "name": name, "status": "online", "busy": False, "labels": [{"name": "self-hosted"}], "group": in_group}

    state.runners = [
        runner(701, f"ci-01-1-{EPOCH}"), runner(702, f"ci-01-2-rf-{EPOCH + 1}"),
        runner(801, f"ci-02-1-{EPOCH}"), runner(802, f"ci-02-3-rf-{EPOCH}"),
        runner(900, "stray"), runner(901, f"ci-01-1-{EPOCH}-x"), runner(902, f"ci-011-1-{EPOCH}"),
        runner(703, f"ci-01-3-{EPOCH}", in_group=9),  # a ci-01 name, but in another group
    ]


def per_caller(work: str, base: str, key_file: str) -> None:
    seed()
    process, socks, log = start(work, base, key_file, [registrar("ci-01"), registrar("ci-02")], "callers")
    one, two = socks["registrar-ci-01"], socks["registrar-ci-02"]
    group = fake.CONFINED["id"]
    inventory = f"/orgs/tyrode-dev/actions/runner-groups/{group}/runners?per_page=100&page=1"
    try:
        # The group is found by its name, read back, then the registration: the labels, group and folder are the
        # broker's. Only the runner's ID and its configuration come back.
        name = f"ci-01-2-{EPOCH}"
        assert call(one, "POST", "/mint", {"name": name}) == (201, {"runner": {"id": 501}, "encoded_jit_config": JIT})
        assert sent()[:4] == [
            ("GET", "/orgs/tyrode-dev/actions/runner-groups?per_page=100&page=1"),
            ("GET", f"/orgs/tyrode-dev/actions/runner-groups/{group}"),
            ("GET", f"/orgs/tyrode-dev/actions/runner-groups/{group}/repositories?per_page=100"),
            ("POST", "/orgs/tyrode-dev/actions/runners/generate-jitconfig"),
        ], sent()
        jit = [entry for entry in state.requests if entry["path"].endswith("generate-jitconfig")][-1]
        assert jit["body"] == {"name": name, "runner_group_id": group, "labels": LABELS["2"], "work_folder": "_work"}, jit
        # Every token it minted holds the organisation's runner write and nothing else: no agents' token exists,
        # and no repository is requested (the standalone CI registrar App has no repository access).
        assert list(state.minted.values()) == [{"permissions": {"organization_self_hosted_runners": "write"}}], state.minted

        # The same set by slot, `-rf` on its own list, a light slot; a slot or set the host does not have is refused.
        for runner_name, labels in ((f"ci-01-3-{EPOCH}", LABELS["3"]), (f"ci-01-5-{EPOCH}", LABELS["5"]), (f"ci-01-6-{EPOCH}", LABELS["6"]),
                                    (f"ci-01-1-rf-{EPOCH}", RELEASE_FIRST["labels"]), (f"ci-01-3-rf-{EPOCH}", RELEASE_FIRST["labels"])):
            before = len(state.requests)
            status, answer = call(one, "POST", "/mint", {"name": runner_name})
            assert status == 201, (runner_name, status, answer)
            posted = [entry for entry in state.requests[before:] if entry["path"].endswith("generate-jitconfig")]
            assert [entry["body"]["labels"] for entry in posted] == [labels], (runner_name, posted)
        for runner_name in (f"ci-01-4-{EPOCH}", f"ci-01-5-rf-{EPOCH}", f"ci-01-6-rf-{EPOCH}"):
            before = len(state.requests)
            assert call(one, "POST", "/mint", {"name": runner_name})[0] == 400, runner_name
            assert len(state.requests) == before, runner_name

        # A mint names exactly one of the caller's own names, nothing else: another host's, a malformed one, extra fields.
        before = len(state.requests)
        for request in ({"name": f"ci-02-1-{EPOCH}"}, {"name": f"ci-011-1-{EPOCH}"}, {"name": f"ci-01-7-{EPOCH}"}, {"name": f"ci-01-1-{EPOCH}0"},
                        {"name": f"ci-01-1-{EPOCH // 10}"}, {"name": f"ci-01-1-rf-rf-{EPOCH}"}, {"name": "wsl-merge-1-x"},
                        {"name": f"ci-01-1-{EPOCH}", "labels": ["self-hosted"]}, {"name": f"ci-01-1-{EPOCH}", "runner_group_id": 1},
                        [f"ci-01-1-{EPOCH}"], {}):
            assert call(one, "POST", "/mint", request)[0] == 400, request
        assert len(state.requests) == before, state.requests[before:]
        assert call(two, "POST", "/mint", {"name": f"ci-01-1-{EPOCH}"})[0] == 400  # the ci-02 socket mints no ci-01 name
        assert call(two, "POST", "/mint", {"name": f"ci-02-3-{EPOCH + 5}"})[0] == 201
        assert call(two, "POST", "/mint", {"name": f"ci-02-1-rf-{EPOCH}"})[0] == 201

        # list and find: the group's runners of this caller's names, read whole; nothing of the other host's, a stray's
        # or another group's.
        for sock, host, wanted in ((one, "ci-01", {701, 702}), (two, "ci-02", {801, 802})):
            status, answer = call(sock, "GET", "/runners")
            names = {entry["id"] for entry in answer["runners"] if entry["id"] < 900}
            assert status == 200 and answer["total_count"] == len(answer["runners"]) and wanted <= names, (host, answer)
            assert all(entry["name"].startswith(f"{host}-") for entry in answer["runners"]), answer
            assert not {entry["name"] for entry in answer["runners"]} & {"stray", f"ci-01-1-{EPOCH}-x", f"ci-011-1-{EPOCH}"}, answer
            assert 703 not in {entry["id"] for entry in answer["runners"]}, answer
            assert set(answer["runners"][0]) == {"id", "name", "status", "busy", "labels"}
        status, answer = call(one, "GET", f"/runners?name=ci-01-1-{EPOCH}")
        assert status == 200 and [entry["id"] for entry in answer["runners"]] == [701], answer
        assert call(one, "GET", f"/runners?name=ci-01-4-{EPOCH}") == (200, {"total_count": 0, "runners": []})
        before = len(state.requests)
        for query in (f"/runners?name=ci-02-1-{EPOCH}", "/runners?name=stray", f"/runners?name=ci-01-1-{EPOCH}&name=ci-01-2-{EPOCH}",
                      "/runners?per_page=1", "/runners?name="):
            assert call(one, "GET", query)[0] == 400, query
        assert len(state.requests) == before

        # delete and drain: an ID of this caller's names in the group only; the other host's runner, a stray, one in
        # another group, an unknown one: 404 and no write upstream, whoever asks.
        before = len(state.requests)
        for sock, runner_id in ((one, 801), (one, 802), (one, 900), (one, 901), (one, 902), (one, 703), (one, 999),
                                (two, 701), (two, 702), (two, 900)):
            for method, path in (("DELETE", f"/runners/{runner_id}"), ("PUT", f"/runners/{runner_id}/drain")):
                status, answer = call(sock, method, path)
                assert status == 404 and "no ci-0" in answer["message"], (sock, method, path, status, answer)
        writes = [entry for entry in state.requests[before:] if entry["method"] != "GET" and not entry["path"].startswith("/app/")]
        assert writes == [], writes
        assert {entry["id"] for entry in state.runners} >= {701, 702, 703, 801, 802, 900, 901, 902}
        assert call(one, "PUT", "/runners/702/drain") == (200, {"status": 200})
        assert state.requests[-1]["method"] == "PUT" and state.requests[-1]["path"] == "/orgs/tyrode-dev/actions/runners/702/labels"
        assert state.requests[-1]["body"] == {"labels": ["wsl-ci-draining"]}
        assert call(one, "DELETE", "/runners/701") == (204, None)
        assert 701 not in {entry["id"] for entry in state.runners} and {801, 802} <= {entry["id"] for entry in state.runners}
        assert call(two, "DELETE", "/runners/801")[0] == 204
        # Only these four operations, nothing else, whatever the path.
        before = len(state.requests)
        for method, path in (("GET", "/orgs/tyrode-dev/actions/runner-groups/12"), ("PATCH", "/runners/801"), ("POST", "/runners"),
                             ("DELETE", "/runners/abc"), ("PUT", "/runners/802/labels"), ("POST", "/mint?x=1"), ("GET", "/health"),
                             ("DELETE", "/runners/0"), ("DELETE", "/runners/1234567890123456789")):
            assert call(one, method, path, {} if method in ("POST", "PATCH") else None)[0] in (400, 403), (method, path)
        assert len(state.requests) == before
    finally:
        stop(process)
    log.seek(0)
    logged = log.read()
    assert f"registrar-ci-01: registered ci-01-2-{EPOCH} as runner" in logged and "deleted runner 701" in logged, logged
    for secret in (JIT, "ghs_", "BEGIN", "Bearer"):
        assert secret not in logged, f"{secret!r} logged: {logged}"


def not_confined(work: str, base: str, key_file: str) -> None:
    """No registration unless GitHub shows the group, now, confined to myParcelle; with the answer kept 60 s."""
    process, socks, log = start(work, base, key_file, [registrar("ci-01", confined_for=0)], "unconfined")
    sock = socks["registrar-ci-01"]
    try:
        for index, (group, repositories, expected) in enumerate((
            ({"allows_public_repositories": True}, None, 409), ({"visibility": "all"}, None, 409), ({"default": True}, None, 409),
            # Not the group the broker resolved, or no longer named so: GitHub shows no such group, nothing registers.
            ({"id": 13}, None, 502), ({"name": "ci-hosts-2"}, None, 502),
            ({}, {"total_count": 2, "repositories": [{"id": fake.MYPARCELLE}, {"id": 1}]}, 409),
            ({}, {"total_count": 1, "repositories": [{"id": 1}]}, 409), ({}, {"total_count": 0, "repositories": []}, 409),
        )):
            seed()
            state.group = {**fake.CONFINED, **group}
            if repositories is not None:
                state.group_repositories = repositories
            status, answer = call(sock, "POST", "/mint", {"name": f"ci-01-1-{EPOCH + index}"})
            assert status == expected, (group, repositories, status, answer)
            assert not any(path.endswith("generate-jitconfig") for _, path in sent()), (group, sent())
        # Back to confined: it registers (nothing about a refusal is kept with confinedFor 0).
        seed()
        assert call(sock, "POST", "/mint", {"name": f"ci-01-1-{EPOCH}"})[0] == 201
        state.group = {**fake.CONFINED, "allows_public_repositories": True}
        assert call(sock, "POST", "/mint", {"name": f"ci-01-1-{EPOCH + 1}"})[0] == 409
    finally:
        stop(process)

    # The kept answer, with a clock: within 60 s a registration goes on with no read of the group; after, it reads again.
    seed()
    module = load("broker", BROKER)
    clock = [1_000_000.0]
    broker = module.Broker(config_of(base, key_file, [registrar("ci-01")]), now=lambda: clock[0])
    served = broker.registrars["registrar-ci-01"]

    def mint(epoch: int) -> int:
        try:
            return served.handle("POST", "/mint", json.dumps({"name": f"ci-01-1-{epoch}"}).encode())[0]
        except module.Refused as refused:
            return refused.status

    assert mint(EPOCH) == 201
    reads = len(state.requests)
    state.group = {**fake.CONFINED, "allows_public_repositories": True}
    clock[0] += 59
    assert mint(EPOCH + 1) == 201
    assert [entry["method"] for entry in state.requests[reads:] if not entry["path"].startswith("/rate_limit")] == ["POST"], state.requests[reads:]
    clock[0] += 2
    assert mint(EPOCH + 2) == 409
    # A refusal is not kept: restoring the group registers again at once.
    state.group = dict(fake.CONFINED)
    assert mint(EPOCH + 3) == 201


def group_made_again(work: str, base: str, key_file: str) -> None:
    """A group deleted and made again has another ID: a read of its runners that fails forgets the ID, so the next
    `list` resolves the name anew, with no mint in between."""
    seed()
    process, socks, log = start(work, base, key_file, [registrar("ci-01")], "again")
    sock = socks["registrar-ci-01"]
    try:
        status, answer = call(sock, "GET", "/runners")
        assert status == 200 and {entry["id"] for entry in answer["runners"]} == {701, 702}, (status, answer)
        state.group = {**fake.CONFINED, "id": 13}
        for entry in state.runners:
            if entry["group"] == fake.CONFINED["id"]:
                entry["group"] = 13
        assert call(sock, "GET", "/runners")[0] == 502  # the old ID is gone from GitHub
        status, answer = call(sock, "GET", "/runners")
        assert status == 200 and {entry["id"] for entry in answer["runners"]} == {701, 702}, (status, answer)
    finally:
        stop(process)


def capped_and_pinned_to_the_caller(work: str, base: str, key_file: str) -> None:
    seed()
    process, socks, log = start(work, base, key_file, [registrar("ci-01", per_hour=3)], "cap")
    try:
        assert [call(socks["registrar-ci-01"], "GET", "/runners")[0] for _ in range(4)] == [200, 200, 200, 429]
    finally:
        stop(process)
    # Another UID, even one that reaches the socket, is refused before GitHub.
    process, socks, log = start(work, base, key_file, [registrar("ci-01", caller="nobody")], "uid")
    try:
        before = len(state.requests)
        status, answer = call(socks["registrar-ci-01"], "POST", "/mint", {"name": f"ci-01-1-{EPOCH}"})
        assert status == 403 and "is not the ci-01 registrar's" in answer["message"] and len(state.requests) == before, (status, answer)
    finally:
        stop(process)
    # The cap is each socket's own: one host's requests do not use up another's.
    process, socks, log = start(work, base, key_file, [registrar("ci-01", per_hour=2), registrar("ci-02", per_hour=2)], "twocaps")
    try:
        assert [call(socks["registrar-ci-01"], "GET", "/runners")[0] for _ in range(3)] == [200, 200, 429]
        assert [call(socks["registrar-ci-02"], "GET", "/runners")[0] for _ in range(3)] == [200, 200, 429]
    finally:
        stop(process)


def configuration(work: str, base: str, key_file: str) -> None:
    """A socket the configuration does not name is not served; nor an agents' account's; a registrar must be well formed."""
    config = os.path.join(work, "strays.json")
    with open(config, "w") as handle:
        json.dump(config_of(base, key_file, [registrar("ci-01")]), handle)
    for name in ("tyrode-dev", "pc-pool", "reviewer", "registrar-ci-02"):
        stray = subprocess.run([sys.executable, BROKER, config, f"{name}={os.path.join(work, name + '.sock')}"], capture_output=True, text=True, timeout=30)
        assert stray.returncode != 0 and "unconfigured" in stray.stderr, (name, stray)
    for broken in ({"socket": "registrar-ci-09"}, {"host": "Ci 01"}, {"group": 12}, {"group": ""}):
        config = os.path.join(work, "broken.json")
        with open(config, "w") as handle:
            json.dump(config_of(base, key_file, [{**registrar("ci-01"), **broken}]), handle)
        result = subprocess.run([sys.executable, BROKER, config, f"registrar-ci-01={os.path.join(work, 'y.sock')}"], capture_output=True, text=True, timeout=30)
        assert result.returncode != 0 and "Traceback" not in result.stderr, (broken, result)
    config = os.path.join(work, "twice.json")
    with open(config, "w") as handle:
        json.dump(config_of(base, key_file, [registrar("ci-01"), registrar("ci-01")]), handle)
    result = subprocess.run([sys.executable, BROKER, config, f"registrar-ci-01={os.path.join(work, 'z.sock')}"], capture_output=True, text=True, timeout=30)
    assert result.returncode != 0 and "share the socket" in result.stderr, result


def main() -> None:
    server = fake.serve()
    base = f"http://127.0.0.1:{server.server_port}"
    with tempfile.TemporaryDirectory() as work:
        key_file = os.path.join(work, "key.pem")
        with open(key_file, "wb") as handle:
            handle.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL, serialization.NoEncryption()))
        per_caller(work, base, key_file)
        not_confined(work, base, key_file)
        group_made_again(work, base, key_file)
        capped_and_pinned_to_the_caller(work, base, key_file)
        configuration(work, base, key_file)
    print("github-registrar-broker: ok")


if __name__ == "__main__":
    main()
