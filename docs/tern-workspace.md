# One private Tern workspace

Open **`https://tern.tyrode.dev`** in a paired browser, or connect from the first window of an enrolled Mac or Windows Tern desktop app, or the native Tern app on an enrolled Android phone, using **`tern-workspace@tern.tyrode.dev:944`**. Both reach the same daemon on `dev-01` over the private WireGuard tunnel. Closing a tab or shutting down a client does not stop a server-side shell. Native access uses QUIC, not SSH, the public web edge, or a relay.

`tern-workspace-daemon` owns the panes. The `tern-workspace-web` (HTTPS via private Caddy) and `tern-workspace-native` (QUIC) frontends attach to its existing Unix socket as `tern-workspace`. Restarting a frontend alone leaves the daemon and running pane processes alone. The daemon's socket lives under the dedicated workspace home because Tern saves its workspace state beside that socket. On a clean daemon restart, Tern restores saved sessions, tab and pane layouts, working directories, and scrollback. Restarting the daemon or rebooting the server still ends running processes: a restored pane starts a new shell, not the old process or its running command. The workspace starts empty on first provision, not each time a device connects.

When the last client leaves an empty workspace, Tern can shut down cleanly. Systemd brings back the daemon and its frontends without opening a pane or connecting to the daemon as a startup probe. The next client attaches to the saved workspace; it may need to reconnect if it arrives during that restart.

The workspace runs as `tern-workspace`, not the SSH administrator. Its writable home is `/var/lib/tern-workspace`, not `/home/alex`. Clone projects and authorize development tools in that account through their normal login flows; do not copy another account's sessions. Loss of this disk is not a reconnect: the workspace home and native host key are in dev-01's [state backup](hosts.md#state-backup-on-dev-01), which a rebuild restores. [Stencil Tern](https://stencil.so/tern#everywhere) is a closed beta, not FOSS. WireGuard and Caddy are self-hosted; Tern's default web client fetches a versioned, integrity-checked WebAssembly asset from `build.stencil.so`. This setup is not a promise of offline operation or zero vendor contact.

## Shared desktop settings and quota widget

Edit [the shared JSON](../modules/home/tern/settings.json) to change a declared
value durably. Objects merge by key; arrays such as `widgets` are replaced
in full.

The settings step reconciles declared keys in the primary user's real,
writable `settings.json`:

| Target | File | Delivery |
|---|---|---|
| macOS (`macbook`) | `~/Library/Application Support/Tern/settings.json` | `atyrode apply` after the generation switch |
| Linux (`dev-01`, `wsl`) | `$XDG_CONFIG_HOME/tern/settings.json` (default `~/.config/tern/settings.json`) | `atyrode apply` after the generation switch |
| Native Windows | `%APPDATA%\Tern\settings.json` | `atyrode windows apply` from NixOS-WSL; `atyrode windows plan` previews without writing |

Missing and different declared keys are listed as changes. An accepted or
unattended apply restores the declared values; until then, a change made in
Tern stays in effect. Undeclared keys stay untouched. A custom
`TERN_CONFIG_DIR` is outside these managed profiles. No endpoint, identity
file, token or daemon is changed.

`atyrode apply` uses the selected closure's settings after switching, including
the native Windows profile when applying WSL. Home Manager activation alone
does not write these files. Preview with `atyrode apply --dry-run` or
`atyrode apply --preview-json`, or `atyrode windows plan` for the native phase
alone. If the local settings file is malformed or read-only, the settings step
fails and leaves it intact.
Fix the JSON or restore writability, then rerun apply. On Windows, declining
the settings changes or encountering a settings error does not stop package
or tunnel reconciliation; a settings error still fails the Windows phase.
On a terminal, `atyrode windows apply` asks about the settings changes only.

The `omp-quota` package is content-pinned in the
[settings package](../modules/home/tern/package.nix). macOS and Linux write
`plugins/omp-quota.path` pointing at the read-only package; Windows copies
the package into `plugins\omp-quota`. Either platform removes the competing
entry name because Tern treats it as a duplicate. The pinned plugin entry is
part of the settings changes, reported as one row; accepting the changes
replaces a differing entry, recursively removing a differing plugin directory.
Other plugins are left alone. Applying settings does not reload plugins or
restart Tern; a running daemon may continue using what it already loaded.

The `away-switch` plugin is not part of this operation: Home Manager declares
it on `dev-01` only, and the declared `widgets` place it on every desktop. It
draws nothing in a window without a `dev-01` host. See
[the dial](agent-tools.md#autopilot).

The Windows runner tests the native profile files and package publication,
not the deployed WSL-to-DrvFS path. The Linux CLI fixture substitutes the
settings helper. The first `atyrode windows plan` on the real host verifies
profile discovery and reading over that path; an authorized apply is needed
to verify writing there.

The `omp-quota/usage` widget invokes `omp` and, when it is installed, `agy`
where the session daemon runs, not on the desktop displaying it, and uses a
saved reset only after a confirmed click on its card. The switches on the card
pause accounts through `auth.accountPolicies` in OMP's settings on that host,
which this repository does not declare, so applies leave them alone. The bar
shows the account of the OMP chat on screen, which the
[autopilot plugin](../modules/home/omp-autopilot/README.md) notes on that host;
without its notes it shows only an icon. A desktop that attaches to another host
needs this plugin too, to tell the host when it shows a pane from elsewhere. The
separate `tern-workspace` account on `dev-01` is intentionally outside this
operation; its hosted sessions do not gain this plugin from the primary user's
settings step. Native Windows also needs `omp` on its own daemon host for quota
data; the widget's display without `omp` and Windows rendering of `material`,
`opacity`, `blur` and `system_traffic_lights` have not been verified on hardware.

### Lighter on battery

On the Mac, the `power-saver` plugin
([source](../modules/home/tern/power-saver/window.luau)) asks macOS every 15
seconds how strong the charger is.

| Power | `material` | `frame_rate` |
|---|---|---|
| Charger of 30 W or more | Glass | display |
| Battery, or a charger under 30 W | Solid | 30 |

It sets these two when Tern starts, when plugins are reloaded and when the
power changes. A look chosen by hand in between stays until then. A charger that
does not report its power changes nothing. `atyrode apply` leaves `material` to
the plugin on the Mac; the value in the shared JSON is for the other machines.

### Restored chats

A chat that Tern wakes, restores after a daemon restart, reopens or forks runs
the installed `omp` launcher, so it has the agents' Git identity, `gh` guard and
tools, at the current OMP version. Two parts give this on the desktop hosts:

- the launcher starts OMP under its own path, which OMP reports to Tern as the
  command that restores the chat;
- the [`omp-launcher` plugin](../modules/home/tern/omp-launcher/host.luau) swaps
  the bare Nix package for `omp` when Tern brings back a chat that reported it
  or was started with it, keeping the chat's arguments. A new chat you start
  with a bare build runs it, and any other omp is left alone. Where neither the
  pane's `PATH` nor your user profile has an `omp`, the chat comes back with the
  program Tern asked for.

A chat in an agent block that was already open when this was activated changes at
its next wake or restore. One typed at a shell prompt does not if it was opened
before then, or runs a bare build: Tern types its command at that prompt, where
no plugin sees it. Quit it once and run `omp --resume`.
`checks/omp/omp-restore.nix` covers both parts.

### Windows browser blocks: WebGL

Tern 0.9.39 with ABKit 0.2.6 cannot render WebGL maps in Windows browser
blocks: the [ABKit Windows build notes](https://github.com/stencil-hq/abkit/blob/main/docs/building.md#windows)
list WebGL as disabled. To switch to Edge WebView2, run this in native
PowerShell as the Windows user who runs Tern, then fully quit and relaunch Tern:

```powershell
[Environment]::SetEnvironmentVariable('STENCIL_WEBKIT','webview2','User')
```

This is a Windows user environment variable, not a managed Tern JSON setting.
[ABKit documents the selector](https://github.com/stencil-hq/abkit/blob/main/docs/installing.md#where),
but not the `webview2` value. [WebGL Report](https://webglreport.com/) confirmed
WebGL inside a block after the switch. The trade-off: agents cannot drive
Windows WebView2 blocks ([tern-sdk #80](https://github.com/stencil-hq/tern-sdk/issues/80)).

To undo, run the following in native PowerShell and fully restart Tern again:

```powershell
[Environment]::SetEnvironmentVariable('STENCIL_WEBKIT',$null,'User')
```

Revisit in [dotfiles #916](https://github.com/atyrode/dotfiles/issues/916)
when ABKit no longer lists WebGL as off on Windows or Tern's release notes
announce WebGL in Windows browser blocks. Clear the override and check WebGL
inside a block on the default engine before leaving it unset.

## First provision

1. **Name and certificate.** Create a DNS-only A record for `tern.tyrode.dev` using `serverAddress` from the [dev-01 overlay addresses](../fleet/machines/dev-01/tern-network.json). From the checkout root, print the value with `jq -r '.serverAddress' fleet/machines/dev-01/tern-network.json`. No proxy, public-address A, or AAAA. `dev-01.tyrode.dev` must still resolve publicly: it is the WireGuard endpoint, not the private website. Issue a dedicated Cloudflare API token with Zone:Read and DNS:Edit restricted to the DNS-01 validation zone. To avoid granting write access to the primary zone, delegate `_acme-challenge.tern.tyrode.dev` by CNAME into a separately managed zone and scope the token there. Where the server has a stable egress IP, restrict the token to it. In an authorized writable checkout, enter the token only at the hidden prompt:

   ```sh
   CLAN_NO_COMMIT=1 nix shell --inputs-from . nixpkgs#age-plugin-se -c \
     clan vars generate dev-01 --generator tern-workspace-dns --flake "$PWD"
   ```

   Publish the Clan-encrypted result through the usual review path, not the token. The private proxy will not serve the placeholder self-signed certificate. ACME renewals neither expose port 80 nor restart the Tern daemon. If a resolver filters private addresses in public DNS, add an exception for **this name** on the resolver you control or return that same A record in private DNS. Do not disable DNS-rebinding protection globally.

2. **Server.** Install the licensed Linux `tern` **0.9.40** from Stencil in the primary user's normal installer location (`~/.local/bin/tern`) if not already present. The system service checks the approved digest before publishing an executable into `/var/lib/tern-workspace-bin`; neither the executable nor Tern account state is redistributed in Git or Nix. An absent or different build fails closed. Review `atyrode apply dev-01 --preview-json` and apply the published revision through the normal [session-preserving activation](atyrode.md#the-mutation-boundary). Do not override a blocked disruption. The workspace's WireGuard and Mac peer keys are already enrolled through Clan, separate from fleet administration.

   On a version change, the installer verifies the staged executable before atomically replacing the old one. A missing or mismatched source leaves the existing file in place and fails the install. Publishing the file does not restart live workspace processes or change the build they are running.

   `wireguard-wg-tern.service` owns the `wg-tern` interface and its per-peer routes. The public uplink stays under networkd; `51837/udp` carries encrypted WireGuard traffic. Workspace HTTPS is overlay-only; direct QUIC on `944/udp` is also overlay-only and limited to peers enrolled for native access. The tunnel starts after the ingress firewall rules and only with a nonempty server key. Stopping the tunnel stops the private Caddy and native listeners before removing the interface; stopping the ingress unit also stops the tunnel before removing its rules.

3. **Clients.** The [public peer inventory](../fleet/tern-workspace.nix) pairs each device's public key with its address from the dev-01 overlay addresses. A `null` peer key admits **no** device at that address. Never paste a private key or a WireGuard configuration into Git, chat or a debugging command.

   | Device | First setup | Afterwards |
   |---|---|---|
   | Mac (`macbook`) | Run `atyrode apply macbook`. nix-darwin configures WireGuard and its native launchd job from the machine's Clan key; no separate GUI profile or On-Demand switch. | The tunnel starts at boot. Use a browser or enroll Tern desktop as described below. |
   | Windows (`wsl`) | For first provisioning, open **Windows Terminal as Administrator**, enter the managed WSL distro (`wsl -d atyrode-nixos`), and run `atyrode apply wsl`. Its Windows phase installs WireGuard and configures the native `atyrode-tern` tunnel, not a VPN inside WSL. Enroll the **public** key the phase reports as `peers.windows.publicKey`, publish and apply on `dev-01`. Running `atyrode windows plan` or `atyrode windows apply` in the managed distro inspects or reruns just that phase. WSL `sudo` alone does not elevate Windows. Once the WireGuard client is installed, a routine apply from a non-elevated terminal still switches the guest and reconciles packages and settings, but reports the tunnel as not checked; without the client it refuses. Use an Administrator terminal whenever the tunnel or its profile must be verified or changed. | Windows Service Control Manager starts the tunnel without WSL, a terminal, a tray window or another UAC approval. Leave unrelated profiles untouched; an automatically chosen local listen port is normal. |
   | Separately granted device (`vballu`) | Its holder creates a tunnel in their own WireGuard client and **generates the key on that device**. Enroll only its public key as `peers.vballu.publicKey`, publish and apply on `dev-01`. Use the interface address and peer Allowed IPs printed below. For its one peer use the [server public key](../vars/per-machine/dev-01/tern-workspace-wireguard/publickey/value), endpoint `dev-01.tyrode.dev:51837`, and keepalive `25`. Leave DNS and listen port unset. | The tunnel admits the device to the workspace address only. Browser control still requires pairing with the web token, which grants full control of the shared shell. |
   | Android | In the Android WireGuard app, create a tunnel and **generate a new key on the phone**. Enroll only its public key as `peers.android.publicKey`, publish and apply on `dev-01`. Use the Android interface address and peer Allowed IPs printed below. Configure one peer with the same server public key, endpoint `dev-01.tyrode.dev:51837`, keepalive `25`, DNS and listen port unset, and only the server's `/32` as Allowed IPs (a dedicated split tunnel, no full-tunnel or other routes). Approve the Android VPN permission. | Android brings up the split tunnel; the browser can use the same URL, and native access is enrolled separately below. There is no `atyrode apply` on Android. |

   On Windows, reserve the native adapter name `atyrode-tern` and the workspace host route (`serverAddress/32`) for this tunnel. The Windows Plan and Apply phases refuse a conflicting native adapter or route during provisioning. At boot, Windows Service Control Manager starts WireGuard itself, not a background conflict monitor. Do not assign the same adapter name or host route to another VPN later.

   From the checkout root, print the WireGuard fields for a client (`vballu` or `android`):

   ```sh
   jq -r --arg device android '"Interface address: \(.clients[$device])/32", "Peer Allowed IPs: \(.serverAddress)/32"' \
     fleet/machines/dev-01/tern-network.json
   ```

4. **Pair each browser once.** WireGuard admits a device to the network; Tern separately authorizes a browser to control the workspace. Retrieve `/var/lib/tern-workspace/.config/tern/web-token` on `dev-01` **only in a private administrator terminal**, then use `https://tern.tyrode.dev/?token=…` for that browser's first successful connection. Treat that link like a shell password: no shared logs, tickets, screenshots or public bookmarks. Bookmark only the bare URL. Tern remembers it in that browser's site storage; clearing site data, changing browser profiles or using private browsing can require pairing again. Never use the browser token for native access, as a proxy credential, or in DNS.

## Enroll a native desktop

1. On macOS or **native Windows (not WSL)**, enroll the two fields `ssh-ed25519 <public-key>` from the desktop user's `~/.ssh/id_ed25519.pub` (`%USERPROFILE%\.ssh\id_ed25519.pub` on Windows) as that device's `nativePublicKey` in the [peer inventory](../fleet/tern-workspace.nix). Leave off any trailing comment. Publish and apply the reviewed change on `dev-01`. The native listener requires at least one peer with both keys enrolled. The native key does not grant SSH access; its private half stays on the desktop.
2. Obtain the native host's public `SHA256:` fingerprint independently, from a trusted administrator login shell on `dev-01`. After activation, read the existing identity using the service account and its config and loader environment:

   ```sh
   state=/var/lib/tern-workspace-native
   systemctl is-active --quiet tern-workspace-native.service &&
     sudo -u tern-workspace test -s "$state/host_key" &&
     sudo -u tern-workspace env HOME="$state" TERN_CONFIG_DIR="$state" \
       XDG_RUNTIME_DIR=/run/tern-workspace-native \
       NIX_LD="$NIX_LD" NIX_LD_LIBRARY_PATH="$NIX_LD_LIBRARY_PATH" \
       /var/lib/tern-workspace-bin/tern remote host-key --state-dir "$state"
   ```

   The state directory is owned by `tern-workspace` with mode `0700`, separate from the daemon's config, browser token, and administrator's per-user Tern service. Share only the fingerprint; never read out or copy `host_key`.

3. With WireGuard up, in Tern's **first** desktop window choose **Add remote host** and enter `tern-workspace@tern.tyrode.dev:944`. Do **not** choose setup over SSH: this listener is already managed by systemd. Compare the prompt with the fingerprint obtained on the server before trusting that hostname and port. Stop if it differs.

The browser workspace uses Tern's first-window key (`""`). Tern matches the local window key on the host; a later desktop window can show an empty or different session set on the very same daemon. Tern does not let the client choose the remote window key ([upstream #204](https://github.com/stencil-hq/tern-sdk/issues/204)). An empty window is not proof of attachment to the shared pane.

## Enroll Android native

Native access on Android is optional and separate from both WireGuard and browser pairing: the browser token is not needed, and a browser can be used separately.

1. In the Android Tern app, choose **Copy device SSH key**. This copies only the public `ssh-ed25519 <public-key>` line; enroll those two fields (no trailing comment) as `peers.android.nativePublicKey` in the [peer inventory](../fleet/tern-workspace.nix). Publish and apply on `dev-01`. The private half stays in the app. Never reuse a desktop's Tern identity or key for the phone.
2. Obtain the native host's `SHA256:` fingerprint independently, with the command under [Enroll a native desktop](#enroll-a-native-desktop).
3. With the Android WireGuard tunnel up, in Tern choose **Add host by address** with host `tern.tyrode.dev:944` and username `tern-workspace`, then connect directly. Do **not** use setup over SSH or a QR code. Compare the host-key prompt with the fingerprint from the server and stop if it differs.

### The operator's own Tern through the tunnel

`operatorHost` in the [peer inventory](../fleet/tern-workspace.nix) admits the listed peers, the phone and the Mac, and no other, to the operator's own Tern on `dev-01`: the user service `tern remote install --user` sets up, a different host from this workspace. This way in needs no relay. `tern-operator-host.service` adds only those rules, so changing the list does not restart the tunnel. The device must already be paired with that Tern.

1. **Phone only:** in the Android WireGuard app, set the peer's keepalive to `25`, save and turn the tunnel on. A recent **Latest handshake** must appear, with Wi-Fi off as well. The Mac's tunnel is already on.
2. In Tern, choose **Add a host by address** on the phone or **Add remote host…** on the Mac. Enter the workspace address with port `8376` (`jq -r '.serverAddress' fleet/machines/dev-01/tern-network.json` prints the address) and act as `alex`. Keep the existing host: it is the way in without the tunnel.
3. Open the new entry with the tunnel on. Tern may ask nothing, because it already knows this host key; if it asks, the fingerprint must be the one of the existing host.
4. To see that the tunnel carries it, look at the WireGuard app while typing: the handshake is recent and the transfer counters rise. The entry's name proves nothing, since Tern tries every address it knows for the same host from either entry.

To withdraw it, empty `operatorHost.peers`, publish and apply on `dev-01`.

Revoke Android native access with `peers.android.nativePublicKey = null`; revoke everything by also nulling its `publicKey`.

Android native acceptance is recorded as verified: a direct attach from the Android app to the `dev-01` workspace showed the browser's **same running pane**, with input visible from both clients.

## Verify and operate

- From a paired device, start a long-running command in a pane. Open the bare URL on a second paired device, confirm the **same pane and changing output**, and type into the same shell. Reboot a client; the URL should open without starting WireGuard manually. For the phone, try both cellular and Wi-Fi. This tests the workspace rather than just a status page or TLS certificate.
- A local Tern 0.9.29 loopback experiment used real QUIC: an approved key attached to the existing daemon's first-window pane, and an unlisted key was rejected. This proves attachment, not a live `dev-01` or Mac/Windows desktop rollout. After activation, verify on each enrolled desktop that the first window shows the browser's **same running pane** and that input from either client appears in the other. With WireGuard disconnected, direct native access must fail.
- On a disposable empty workspace, leave the unpaired page open for at least 30 seconds, then pair and open a pane. Close the last pane and disconnect; after the idle restart, reconnect from the same browser and confirm you can open a pane without pairing again.
- On `dev-01`, `systemctl is-active wireguard-wg-tern tern-workspace-daemon tern-workspace-web tern-workspace-caddy tern-workspace-native` and `sudo wg show wg-tern latest-handshakes` separate application, ingress and peer failures. An enrolled client routes only the server's overlay address (`serverAddress/32`); the server admits HTTPS and, for native-enrolled peers, QUIC, not SSH or peer-to-peer traffic. Off-VPN clients should not reach either endpoint. Private DNS resolution alone proves neither a connection nor authorization.
- To revoke only native access, set that peer's `nativePublicKey` to `null`. To revoke all access, set both `nativePublicKey` and `publicKey` to `null`. Publish and apply on `dev-01`. For the Mac, replace the WireGuard public-key reference rather than deleting Clan's generated files. No other device's key needs to change. If browser authorization may have leaked, also rotate Tern's browser token during an announced **frontend-only** maintenance window and pair the remaining browsers again. The daemon owns the panes.
- Both frontend credentials grant control of the shared development shell. This is not read-only guest access or a per-user permission model. Do not hand out a peer's private key or browser link. Guests are outside this deployment.

### Workspace tool updates and daemon maintenance

Updating only OMP or Git leaves the daemon, installer, web and native unit
definitions unchanged. The daemon keeps running and preserves its sessions.
Native connections can still be interrupted if an update restarts WireGuard or
the ingress filter, which the native frontend depends on.

NixOS activation atomically repoints `/etc/static`, so new processes that
resolve tools on the daemon's `PATH` (for example, a
[host plugin's direct process launches](https://docs.stencil.so/tern/guides/io.html#processes))
find the activated versions. This is not the workspace user's login `PATH`:
shell panes start in a fresh login environment, and the
[agent-block command](https://docs.stencil.so/tern/scripts/sessions.html#shell-and-agent-blocks)
also runs through a login shell. This change does not add tools to either shell's
`PATH`.

The daemon unit sets `restartIfChanged = false` and `stopIfChanged = false`
(and treats exit status 143 from SIGTERM as success). A switch, including the
first one that introduces these settings, never restarts or stops it, and
`atyrode apply` reports it as kept rather than disrupted. A changed daemon
definition, or a newly staged approved Tern executable, takes effect only at the
next restart of the daemon.

Rolling back to a generation whose daemon unit lacks these settings restarts the
daemon, which ends running panes. The preview blocks that rollback; drain the
workspace sessions first.

To adopt a changed definition or a new executable, schedule a maintenance
window, drain the workspace sessions (finish or save running work), then run
`sudo systemctl restart tern-workspace-daemon.service` on `dev-01`. Its
`Requires=` re-runs the installer and the frontends follow the daemon. Verify
the daemon and frontends are active with the `systemctl is-active` line above
and reconnect. The `Restart=always` restart after Tern exits on an idle empty
workspace also starts the new definition.

## WSL host picker

The Mac's Tern desktop host picker also offers **`alex@wsl.fleet:944`**: the Linux guest of the Windows machine, as the account `alex`. It is a **separate host** with its own panes, not the `dev-01` workspace and not a shared session. Windows PowerShell and the Windows desktop are not on this host; a native Windows host is a separate design and is not included.

- **Path.** Native QUIC over the fleet WireGuard overlay only: `wsl.fleet` resolves to the IPv6 address derived from the Clan-generated `dev-01` public prefix and the per-host suffix (the `.value` files), the same address `wireguard-fleet.service` gives the guest. There is no public listener, relay, password, or fallback; if the overlay is down the host is unreachable.
- **Ingress.** `wsl-tern-ingress.service` installs the rules that allow only the Mac’s fleet address through the `fleet` interface. The frontend stays off if those rules cannot be installed. NixOS-WSL masks its general `firewall.service`; leave it masked.
- **Services.** `wsl-tern-daemon.service` owns the panes as `alex`. The QUIC frontend, `wsl-tern-native.service`, follows the daemon and fleet tunnel; stopping the tunnel does not stop the daemon. `wsl-tern-install.service` publishes the verified executable to `/var/lib/wsl-tern-bin/tern`. The frontend keeps its separate host identity under `/var/lib/wsl-tern-native` (owner `alex`, mode `0700`).
- **Authorization.** Only the Mac's existing configured Tern Ed25519 public key (`nativePublicKey` of `macbook` in the [peer inventory](../fleet/tern-workspace.nix)) is allowed. No SSH authorization is added or changed, and there is no unauthenticated mode.
- **Binary.** Stage the official Linux x86-64 **Tern 0.9.30** in WSL as `alex`: extract `tern/tern` from your Stencil download to `~/.local/bin/tern` (mode `0755`). Do not overwrite an existing installation. The Windows desktop app does not supply this executable. Without the executable, the units stay off. If you stage it after applying WSL, run `sudo systemctl start wsl-tern-daemon.service` to verify and publish it and start the services.
- **Guest lifetime.** The host is reachable only while the WSL guest is running. A guest shutdown ends running processes; reopening restores saved layout, not those processes.

**First connection.** Choose **Add remote host**, not setup over SSH, and enter `alex@wsl.fleet:944`. Compare the prompt with the real host key fingerprint read independently in a trusted WSL shell, and stop if it differs:

```sh
state=/var/lib/wsl-tern-native
systemctl is-active --quiet wsl-tern-native.service &&
  test -s "$state/host_key" &&
  env HOME="$state" TERN_CONFIG_DIR="$state" \
    XDG_RUNTIME_DIR=/run/wsl-tern-native \
    /var/lib/wsl-tern-bin/tern remote host-key --state-dir "$state"
```

Share only the fingerprint; never read out or copy `host_key`. Verify once with `systemctl is-active wireguard-fleet wsl-tern-daemon wsl-tern-native`.

## Mac host picker (Windows to Mac)

The native Windows Tern desktop can also connect to the Mac's own Tern: a **separate host** from the `dev-01` shared workspace. The launch agent uses the executable declared by the existing `/Applications/Tern.app` after checking its code signature; it does not pin an app version, download it, replace it, or restart the desktop app. The user-scoped launch agent `dev.atyrode.tern-mac-host` runs `remote serve --user --relay none` on UDP/9443, bound to the Mac's fleet address only, and authorizes only the Windows desktop's Tern key (`peers.windows.nativePublicKey` in the [peer inventory](../fleet/tern-workspace.nix)). The port is 9443, not 944, because the non-root launch agent cannot bind a port below 1024 on macOS. No SSH access or PF rule is added, and there is no public shell or relay. It works only while the Mac is awake with its owner logged in and the app present, and `dev-01` and the Mac's fleet tunnel are up.

On Windows, create a **separate** native WireGuard profile named `atyrode-mac`. It must not reuse `atyrode-tern`, `wsl`, or any other profile. Let WireGuard generate the private key locally and never paste it anywhere. Its public key must equal `clientWireGuardPublicKey` in [`fleet/mac-tern-host.nix`](../fleet/mac-tern-host.nix), which the hub admits; if it differs, stop and publish the reviewed public key first. From the checkout root, print the public fields (no secret is read):

```sh
nix eval --raw --file fleet/mac-tern-host.nix --apply \
  'h: "Address = ${h.clientAddress}/128\n\n[Peer]\nPublicKey = ${h.serverPublicKey}\nAllowedIPs = ${h.address}/128\nEndpoint = ${h.endpoint}:${toString h.endpointPort}\nPersistentKeepalive = 25\n"'
```

Paste these fields after `PrivateKey` in the existing `[Interface]` section. Keep the private key WireGuard generated; remove any `ListenPort` line.

Leave DNS and listen port unset. `AllowedIPs` is only the Mac's single `/128`: Windows carries no other fleet route. The hub (`dev-01`, [`modules/nixos/mac-tern-fleet.nix`](../modules/nixos/mac-tern-fleet.nix)) limits this peer to client-to-Mac UDP/9443 and back and drops every other packet to or from the Windows address. No global firewall or WSL setting changes.

If a manual networkd reload on `dev-01` drops the Windows peer, restart `mac-tern-fleet-peer.service` on `dev-01` to re-enroll it. A missing peer fails closed; do not widen the tunnel or the firewall to recover it.

**First connection.** A `.fleet` name for the Mac is not known to resolve natively on Windows, so do not rely on one. For the one-time setup, use the bracketed IPv6 literal printed as `AllowedIPs` (without `/128`) in Tern's **Add remote host** (not setup over SSH): `<mac-username>@[<that-address>]:9443`, where the username is the Mac account that is logged in. Switch to a name only after verifying it resolves on Windows natively.

Before trusting the prompt, read the Mac's host-key fingerprint independently, from a trusted shell on the Mac as its owner. This reads the state directory the launch agent uses, `~/.local/state/tern-mac-host`, and the executable the app bundle declares:

```sh
state="$HOME/.local/state/tern-mac-host"
app=/Applications/Tern.app
exe="$(/usr/bin/plutil -extract CFBundleExecutable raw -o - "$app/Contents/Info.plist")" &&
  test -s "$state/host_key" &&
  "$app/Contents/MacOS/$exe" remote host-key --state-dir "$state"
```

Compare only the `SHA256:` fingerprint with the Windows prompt and stop if it differs. Never print, copy or share `host_key`.

**Not yet physically verified:** the Windows `atyrode-mac` tunnel, the hub peer on `dev-01`, the Mac listener, the Tern prompt and fingerprint, and a real attach have not been exercised on hardware. In particular, `remote host-key` output on the Mac and the bracketed-literal host entry are unconfirmed. Treat a connection and a typed command in a Mac pane as the acceptance test; a mere tunnel handshake is not.
