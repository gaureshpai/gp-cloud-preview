# How to verify a preview

## Before opening a pull request

Run `./scripts/check` on Linux. Use Python 3.11+, Ruff 0.12.8, Git, curl,
Bash and ShellCheck. Install Go, promtool and a Caddy build with the
Cloudflare module to include the conditional checks. The local tests use
temporary state and substitute Docker commands. They do not install services.

## What CI runs

Open the pull request's **CI** run and expand **Test installed preview
lifecycle on disposable runner**. The job uses a fresh Ubuntu 24.04 VM.
**Never run [this script](../tests/installed-preview.sh) on a shared or
deployed host.** It replaces service configuration, changes the checked-out
Caddyfile, installs test credentials and binds ports 80 and 443.

1. Install the service, start it under systemd and check loopback health.
2. Enable the managed Caddy service with a temporary wildcard certificate.
   Run the [TLS smoke test](../scripts/gp-cloud-tls-smoke) against loopback.
   Check redirects, the certificate, allowed routes and denied paths.
3. Create three [fixture](../fixtures/README.md) commits. Git maps one
   allowlisted URL to this repository inside the test service. The worker
   clones it, checks out the requested SHA and builds with Docker Buildx.
4. Request the first commit while the repository points at the third.
   Check that HTTPS serves `gp-cloud smoke one`. Deploy the unhealthy commit,
   verify the health failure in its log and request the original page again.
5. Deploy the last commit. The same URL must serve `gp-cloud smoke two`.
   Confirm the first deployment is superseded. Restart the control service,
   check the same URL, then stop the deployment. Expect HTTP 404. Check
   removal of workspaces, containers, networks and tagged images.
6. Send a signed synthetic `/deploy` event through HTTPS. Verify replay
   rejection, read the PR page, then send a signed close event and check
   removal again.

The job ends with `Preview lifecycle passed` only after all assertions pass.

## What to verify on your host

The test supplies the PR head directly and uses a local certificate. Follow
[Hosting](HOSTING.md) to check real DNS, certificate issuance and renewal,
then run `./scripts/gp-cloud-tls-smoke YOUR_DOMAIN` from another machine.
On a disposable allowlisted PR, comment `/deploy`, check the webhook delivery
and compare the running SHA with the PR head. Open the link and close the PR
to confirm cleanup. Check private clone permissions, GitHub status comments,
Vault and monitoring separately if you use them.
