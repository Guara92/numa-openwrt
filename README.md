# numa-openwrt

Reproducible builds of [numa][numa] for one device: the GL.iNet Flint 4
(GL-BE14000, MT7988A) on firmware 4.11.0 or later (OpenWrt 25.12, `apk`).
Each release is one signed `.apk` that the operator copies to the router by
hand. The router-side tooling stages a candidate on `:5399`, health-checks it,
then moves `:53` over with an automatic rollback path.

Not supported: OpenWrt 21.02 and `opkg`, the GL 4.9.x firmware line, generic
OpenWrt, other SoCs and other architectures.

numa becomes the primary resolver on `:53`; dnsmasq stays for DHCP and local
names on `:5354`. Cutover is per DHCP pool, so clients are unaffected until
they renew. There is no apk repository, no index and no self-update: nothing on
the router fetches from the internet by itself. `numa-ctl upgrade` and
`numa-ctl stage --variant` download a release only when you run them.

Build inputs and verified facts are in [docs/NOTES.md](docs/NOTES.md); the
reasoning behind the shipped choices is in
[docs/DECISIONS.md](docs/DECISIONS.md); operations are in
[docs/RUNBOOK.md](docs/RUNBOOK.md).

## Layout

```text
numa-openwrt/
├── upstream.lock                    pinned upstream tag, rust, build rev
├── targets/flint4.features          cpuinfo features of the target
├── keys/numa-openwrt.pem            public half of the package signing key
├── scripts/
│   ├── prepare-src.sh               clone tag, verify sha
│   ├── build.sh                     VARIANT=<cpu> -> dist/numa-<cpu>
│   ├── check-features.sh            rustc features subset of targets/flint4.features
│   ├── check-config.sh              shipped configs load with no unknown key
│   ├── smoke.sh                     native dual-stack network smoke test
│   ├── mkapk.sh                     signed numa-<version>.apk
│   └── check-apk.sh                 verify, install, upgrade, downgrade, reproducibility
├── pkg/
│   ├── apk/{post-install,post-upgrade,pre-deinstall}
│   └── root/
│       ├── etc/init.d/numa          procd service
│       ├── etc/numa/numa.toml.example
│       ├── etc/numa/canary-block.txt
│       ├── etc/numa/allow.txt       local allowlist, merged with the blocklists
│       ├── lib/upgrade/keep.d/numa  "/etc/numa/"
│       └── usr/sbin/numa-ctl
├── tests/smoke.toml
├── bootstrap.sh                     first install on the router
├── docs/{RUNBOOK.md,NOTES.md,DECISIONS.md}
└── .github/workflows/{watch-upstream.yml,build.yml}
```

## Build

CI (`build.yml`, `ubuntu-26.04-arm`) is the reference build. Locally:

```sh
rustup target add aarch64-unknown-linux-musl
sh scripts/prepare-src.sh
sh scripts/check-features.sh                  # cortex-a73 variant
VARIANT=generic sh scripts/build.sh
sudo VARIANT=generic sh scripts/smoke.sh
```

Then package and sign. `mkapk.sh` needs apk-tools 3.0.5 built with the openssl
backend (the recipe is in `build.yml`; the mbedtls backend does not sign here)
and the private key, which is not in the repo:

```sh
APK=/path/to/apk KEY=/path/to/numa-openwrt.key.pem VERIFY_KEYS_DIR=keys \
    sh scripts/mkapk.sh                       # -> dist/numa-<version>.apk
```

## Router

The release carries `numa-<version>.apk` and its `.sha256`. Download them on a
PC, check the checksum, and copy three files to the router. `-O` is needed
because OpenWrt has no sftp-server and OpenSSH 9 defaults `scp` to SFTP.

```sh
sha256sum -c numa-<version>.apk.sha256
scp -O bootstrap.sh keys/numa-openwrt.pem numa-<version>.apk root@router:/tmp/
ssh root@router 'sh /tmp/bootstrap.sh /tmp/numa-openwrt.pem /tmp/numa-<version>.apk'
```

All commands below run on the router as `root`:

```sh
numa-ctl gen-config --apply
numa-ctl stage --apk /etc/numa/pkgcache/numa-<version>.apk
numa-ctl enable                         # hand :53 to numa, health-check, watchdog
numa-ctl cutover lan                    # point one pool's DNS at the router
```

Upgrade is one command on the router:

```sh
numa-ctl upgrade                        # download the latest release if it is newer, else stop
numa-ctl upgrade --version 0.25.2-r2    # that release, older ones too
numa-ctl upgrade /tmp/numa-<version>.apk   # a file copied over by hand
```

`numa-ctl rollback` installs the previous cached package. Removal is
`apk del numa`. The public key is trusted by `bootstrap.sh` copying it to
`/etc/apk/keys/`; every package is checked against it by `apk` itself, however it
arrived.

### Dashboard / API

numa serves its dashboard and API from `numa.toml` on `api_bind_addr` (the
pool's v4, set by `gen-config`, e.g. `192.168.1.1`) and `api_port` (default
`5380`). This is separate from the DNS listener on `:53`. It is plain HTTP, so
the token is a gate, not transport encryption.

```text
http://<api_bind_addr>:<api_port>       # e.g. http://192.168.1.1:5380
```

Loopback is unauthenticated only when the request names this host: `localhost`,
a `*.localhost` name, an IP literal, or exactly `numa.numa` (case-insensitive;
numa's own dashboard name). Any other `Host`, including another `*.numa` service
name, needs the token even from loopback. `/health` is always open. Every other
client, including the LAN address, must present the API token:

- browser: the HTTP Basic prompt - any username, the token as the password
- API clients: `Authorization: Bearer <token>`, or Basic

The 64-hex token is minted on first start, stored owner-only at
`<data_dir>/api_token` (here `/etc/numa/state/api_token`), and printed on the
router with `numa token -c /etc/numa/numa.toml`. The bare `numa token` reads
`data_dir` from a config in the working directory and otherwise falls back to
`/var/lib/numa`, which here is a symlink to `/etc/numa/state`, so pass `-c` to
be sure. Pin it with `[server] api_token` in `numa.toml` or `NUMA_API_TOKEN`
(env wins).

Hard rules and the firmware-upgrade procedure are in the runbook. Anything
touching DHCP or the GL web UI can take DNS and DHCP down; read it first.

## Conventions

- Router scripts are POSIX `sh` for BusyBox ash (`shellcheck -s sh`).
- On the router: `apk`, `dig`, `curl`, `flock`, `timeout`, `pidof`, `jsonfilter`,
  `ubus`, `uci`. The scripts assume them and do not probe for alternatives.
- The repo contains no site data; the config is generated on the router.
- Every GitHub Action is pinned by commit SHA.

[numa]: https://github.com/razvandimescu/numa
