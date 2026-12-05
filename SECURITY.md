# Security policy

Please report vulnerabilities privately through GitHub Security Advisories for
`GroupTherapyOrg/Snapshot.jl`. Do not include secrets or unpublished notebook
content in a public issue.

Snapshot.jl supports Julia 1.12 and 1.13 (`~1.12, ~1.13`). Security fixes are
made on the default branch and released in versioned updates.

## Trust model

- Exporting runs notebook code with the permissions of the Julia process.
  Snapshot.jl does not sandbox untrusted notebooks or their package build code.
- Run untrusted or community-supplied notebooks only in a disposable,
  network-restricted sandbox with no credentials and explicit CPU, memory,
  process, and filesystem limits.
- Generated HTML, islands, and published `report.json` diagnostics are intended
  for static hosting; build-host filesystem paths and internal wrapper symbols
  are scrubbed from generated diagnostics, though notebook cell source code in
  authored notebooks remains visible when cells are un-folded.
- Generated HTML and scripts are author-controlled content. Serve them from an
  origin isolated from sessions, administration APIs, and other authors.
- Commit or checksum-lock compiler inputs and CI actions when reproducible
  publishing or provenance matters.
