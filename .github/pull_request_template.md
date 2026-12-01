## What and why

<!-- What changes, why, and the issue it closes if there is one. -->

## Checks

- [ ] `forge test` passes (default profile, solc 0.8.26).
- [ ] `FOUNDRY_PROFILE=ci forge test` passes (Solar).
- [ ] A bug fix comes with a test that fails without it. New tests read the clock with `vm.getBlockTimestamp()` and `vm.getBlockNumber()`.
- [ ] If `src/` changed: every contract is under 24 KB, `PactVaultDeployer` included.
- [ ] If an ABI changed: `npm run sync` was run after `forge build`, and its output is committed.
- [ ] If `web/` changed: `npm run lint` and `npm run build` pass in `web/`.
- [ ] If behaviour changed: README.md, ARCHITECTURE.md and the NatSpec say what the code now does.
- [ ] No Known limitation is softened. One changes only when the code it describes changes, and this pull request names the test that shows it.
