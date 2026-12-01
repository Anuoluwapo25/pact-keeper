<!-- OWNER-TODO: switch on private vulnerability reporting in this repository's settings before publishing this file; the steps below depend on it. Then delete this line. -->
# Security policy

Pact is hackathon code. It has not been audited, it runs on testnet only, and it must not hold real funds. There is no bug bounty.

## Reporting a vulnerability

Report it privately, through GitHub's private vulnerability reporting on this repository: open the **Security** tab and choose **Report a vulnerability**. Never put a vulnerability in a public issue, pull request or discussion.

Include:

- Where the problem is: the contract and function, or the page of the web app.
- What an attacker can do, and what it costs them.
- How to reproduce it. A Foundry test that shows the problem under `forge test` is best. Otherwise, the steps you took.
- The commit you tested.

Reproduce on a local chain or a fork, not against the testnet deployment that other people use.

## What to expect

The report stays private between you and the repository's maintainers, and any follow-up happens in it. There is no promised response time and no reward.

## Scope

In scope:

- The contracts in `src/`.
- The web app in `web/`.

Not in scope:

- Everything listed under [Known limitations](README.md#known-limitations) in the README. These are known and public, and they are not vulnerabilities to report. A finding that goes further than a limitation as written is in scope.
- The tests, and the deploy and demo scripts in `script/`.
- The private keys in the README and the scripts. They are anvil's public test keys.
- The RPC URL in the web app's JavaScript bundle. It is public by design (see `web/README.md`).
- The libraries in `lib/`. Report a problem there to the library's own project.
