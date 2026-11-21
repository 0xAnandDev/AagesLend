# Security

AagesLend is a portfolio project deployed only to testnets with mock tokens. It has not been professionally audited. Do not use it with real funds.

- Threat model, findings and mitigations: [docs/security-review.md](docs/security-review.md)
- Static analysis: Slither runs on every push (`.github/workflows/main.yml`) and fails on medium or higher.

## Reporting a vulnerability

Please open a [private security advisory](../../security/advisories/new) on this repository rather than a public issue. Include the affected contract or file, a short description and, if you can, a Foundry test that reproduces it.
