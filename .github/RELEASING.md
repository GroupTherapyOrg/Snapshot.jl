# Releasing Snapshot

Snapshot uses `@JuliaRegistrator register` with `TagBot.yml`, matching
`Therapy.jl` and `WasmTarget.jl` across GroupTherapyOrg.

## Release flow

1. Update the `version` in `Project.toml` and add a matching section in
   `CHANGELOG.md` in a pull request, and wait for all required CI checks to pass.
2. Merge the pull request into `main` and confirm CI passes on the `main`
   merge commit.
3. Comment on the release commit (or PR) with `Release notes:` so TagBot
   includes them in the GitHub release:

```text
@JuliaRegistrator register

Release notes:
<concise summary of the release>
```

4. Wait for the Julia General registry PR to merge.
5. `TagBot.yml` automatically creates the GitHub tag and release once the new
   version is live in General. Confirm the version is registered before updating
   downstream compat bounds.

Do not hand-edit or reuse a released version after JuliaRegistrator has
accepted it. Publish a new patch release instead.
