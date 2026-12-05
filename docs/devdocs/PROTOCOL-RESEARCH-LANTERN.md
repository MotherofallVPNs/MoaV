# Lantern server-manager assessment

Status: **research note only**. Lantern is not an enabled MoaV protocol, and this
document does not approve an integration.

Issue: [#334](https://github.com/MotherofallVPNs/MoaV/issues/334).

## What changed in the self-hosting picture

The earlier assessment in #334 said that Lantern had no self-hostable server
component. That is no longer a complete description.
[`getlantern/lantern-server-manager`](https://github.com/getlantern/lantern-server-manager)
provides a server control plane with Docker and binary deployment, a REST API,
initial access tokens, share links, and user revocation.

At the inspected revision
[`6910e75ce3e76d1fc848c4b97ea07fe1a5f305e5`](https://github.com/getlantern/lantern-server-manager/tree/6910e75ce3e76d1fc848c4b97ea07fe1a5f305e5),
the implementation shows a narrower data plane than Lantern's client-side
fronting and WATER transports:

- `common/singbox.go` generates a Shadowsocks inbound with method
  `chacha20-ietf-poly1305` and per-user passwords.
- The client configuration is a Shadowsocks outbound pointing at that port.
- The proxy executable is `lantern-box`, packaged as `sing-box-extensions`;
  the manager writes `/etc/lantern-box/config.json` and restarts the service
  after user changes.
- `RevokeUser` expects the first inbound to be Shadowsocks and removes the
  named user from its user list.

This is evidence for a self-hosted Shadowsocks control plane. It does **not**
show that the manager exposes Lantern's domain-fronting network, centrally
distributed proxies, DNS tunneling, AMP caching, or WATER transports. Those
parts should not be claimed as self-hostable from this repository alone.

## Integration implication

MoaV already operates Shadowsocks-2022, while the manager's generated profile
uses `chacha20-ietf-poly1305`. The method and client-profile difference means
configuration compatibility still needs a live test; it does not prove that a
MoaV user bundle can be imported directly into the Lantern app.

Adding the manager as another service would also add a second source of user
identity, access-link expiry, password storage, and proxy restarts. That cost
is only justified if its Lantern-app onboarding or sharing flow provides a
clear benefit beyond MoaV's existing provisioning.

## Timeboxed validation before any implementation

1. Pin the manager and `lantern-box` versions, including image digests, and
   review their licenses and bundled dependency notices.
2. In a disposable environment, inspect the generated server configuration and
   verify the actual transport, port, firewall, TLS, and volume requirements.
3. Test whether the Lantern app accepts a MoaV-generated profile and whether a
   manager-generated profile works with the intended client. Do not infer
   censorship resistance from the Shadowsocks label alone.
4. Exercise user creation, share-link expiry, revocation, restart behavior,
   backup of the root access key, and recovery from a lost key.
5. Determine whether per-user traffic counters and health checks can be
   exported into MoaV's existing monitoring without scraping manager state.
6. Decide whether any integration should reuse the data plane directly, adapt
   the manager API, or remain a client interoperability note. A full protocol
   integration must still follow
   [the protocol checklist](PROTOCOL-INTEGRATION-CHECKLIST.md).
