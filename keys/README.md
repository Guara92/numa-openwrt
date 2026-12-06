# Signing keys

`numa-openwrt.pem` is the public half of the RSA-4096 key that signs every
release package. It is committed and is copied to the router by hand:

    scp -O keys/numa-openwrt.pem root@router:/etc/apk/keys/

`numa-openwrt.key.pem` is the private half. It is gitignored, and its only other
copy is the `APK_SIGNING_KEY` repository secret used by the release job.

A package signed with this key installs only where the public half is in
`/etc/apk/keys/`. Rotating the key means provisioning the new public half on
the router by hand, so there is one key and one device.
