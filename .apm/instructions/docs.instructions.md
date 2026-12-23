---
description: "Rules for documents: frontmatter keys, the path checker, what never goes into a doc, tables homelab-apps relies on"
applyTo: "docs/**,**/README.md,AGENTS.md"
---

# Documents

After an edit run `bash scripts/check-docs.sh`: it reports every repo path a document mentions that does
not exist. After renaming or removing something, `git grep` its old name too, comments in `iac/` and
`gitops/` and the files in `.apm/` included.

- **Never say where a person keeps a secret.** The repository is public. Name what is needed and its
  OpenBao path, nothing else.
- **Never write a version number into a doc.** Link to the file that pins it.
- **The reason for a decision changes only when the decision does.** Do not reword it on the way.
- **Two tables in `docs/architecture.md` are read by a script in `homelab-apps`** (`validate-app.sh` of its
  skill `onboarding-to-homelab`). It fails when no line starts with `| <app> |`, so each custom app has a
  row of that form in the technology table, and it warns when an API is missing in the ServiceAccounts table.

## Frontmatter

The root `README.md`, `AGENTS.md` and every `docs/*.md` start with a YAML block. Keep it, update `description` and
`tags` when what the document covers changes, and give a new document one.

- `type`: one of `repository` (root README), `agent-guide` (`AGENTS.md`), `component`, `reference`,
  `guide`, `proposal`.
- `description`: one sentence, what the document covers today.
- `tags`: lowercase kebab-case list, capabilities (`networking`, `secrets`) and systems (`argocd`,
  `authentik`). Tag what has a section of its own, not passing mentions.
- `component`: the unit's name, only with `type: component`.
