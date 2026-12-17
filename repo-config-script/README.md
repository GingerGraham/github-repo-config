# gh-repo-baseline

Applies a standard set of settings, team access and rulesets to a GitHub repository, from one script and an INI file.

Run it as often as you like. It compares the repository with your configuration and writes only the differences.

Version 2.2.0.

Upgrading from 1.x: rulesets no longer merge with the built-in ones. If your file has any `[ruleset]` section, check that each ruleset you want is written out in full. A short override such as only `bypass_teams` now stops with `rules is empty`.

## Before first use

Testing has mostly used a simulated `gh` CLI. Against real GitHub, only an earlier version has created branch and tag rulesets on a public personal repository. Organisation repositories and bash 3.2 are untested.

Try a sandbox repository first and run it twice. The second run should report `changed=0`.

## Requirements

| Requirement | Detail |
|---|---|
| Shell | bash 3.2 or later. You can start the script from zsh or sh, and it switches to bash |
| GitHub CLI | `gh`, installed and authenticated ([install guide](https://cli.github.com)) |
| Permissions | Admin on the repository. Creating one also needs permission to create repositories in the organisation |
| Teams | Must already exist in the organisation |
| GitHub plan | Rulesets on private repositories need a paid plan. Push rulesets need Team or Enterprise. `internal` visibility and `evaluate` enforcement need Enterprise |

No `yq` or Python is needed. `jq` is needed only for a [JSON config file](#whole-repository-as-json). Where installed, it also checks [ruleset files](#rulesets-from-files) before they are sent.

## Personal and public repositories

The baseline is designed for private organisation repositories. Elsewhere the script skips what GitHub does not offer and logs a `[WARN]`.

| Setting | Organisation, private or internal | Organisation, public | Personal account |
|---|---|---|---|
| `allow_forking` | Applied | Skipped | Skipped |
| Push rulesets | Applied | Skipped | Skipped |
| `[teams]` and `bypass_teams` | Applied | Applied | Skipped |

On GitHub Free, rulesets work on public repositories only.

## Install

```bash
chmod +x gh-repo-baseline.sh
gh auth login
gh auth status
```

On Windows, run it inside WSL, with `gh` installed and authenticated in that distribution.

For GitHub Enterprise Server or GHE.com, set the host first:

```bash
export GH_HOST=github.example.com
gh auth login --hostname "$GH_HOST"
```

For unattended runs, `gh` reads a token from the `GH_TOKEN` environment variable. Never put a token in the INI file.

## Files

| File | Purpose |
|---|---|
| `gh-repo-baseline.sh` | The script, including the built-in defaults |
| `repo-baseline.example.ini` | A typical customer file. Start here |
| `repo-baseline.full.ini` | Every supported option, with comments |

## First run

1. Copy the example and set the organisation, repository and teams.

   ```bash
   cp repo-baseline.example.ini customer.ini
   ```

2. Preview. Nothing is written to GitHub.

   ```bash
   ./gh-repo-baseline.sh -c customer.ini --dry-run
   ```

3. Apply with rulesets switched off, so you can push the initial content directly.

   ```bash
   ./gh-repo-baseline.sh -c customer.ini --enforcement disabled
   ```

4. Push the initial content, including `.github/CODEOWNERS` and any workflows.

5. Add your workflow job names to `status_checks`, then apply in full.

   ```bash
   ./gh-repo-baseline.sh -c customer.ini
   ```

On a repository that already has content, skip steps 3 and 4.

If the repository does not exist and `create_if_missing = true`, a dry run can only report that it would be created.

## Command line

| Option | Description |
|---|---|
| `-c`, `--config FILE` | INI or JSON file that overrides the defaults |
| `-o`, `--owner ORG` | Organisation. Overrides the file |
| `-r`, `--repo NAME` | Repository. Overrides the file |
| `-n`, `--dry-run` | Show what would change |
| `--enforcement MODE` | Set **every** ruleset to `active`, `disabled` or `evaluate` |
| `--log-dir DIR` | Log directory. Default `./logs` |
| `--export-unmanaged DIR` | Save rulesets the config does not manage as JSON files |
| `--export-config FILE` | Write a repository's settings to a `.json` file and stop. Read only. Needs `-o` and `-r` |
| `--accept-unverified` | Without `jq`, apply ruleset files without prompting |
| `--print-defaults` | Print the built-in defaults |
| `--version` | Print the version |
| `-h`, `--help` | Show help |

One file can serve several repositories:

```bash
for repo in lza-config-preprod lza-config-prod; do
  ./gh-repo-baseline.sh -c customer.ini --repo "$repo" --dry-run
done
```

## Configuration

### How files combine

Rulesets and other settings behave differently.

**Rulesets are all or nothing.**

| Your file | Rulesets applied |
|---|---|
| No `[ruleset]` section | The built-in [default rulesets](#default-rulesets) |
| One or more `[ruleset]` sections | Only yours. Nothing is inherited from the built-in ones, even under the same name |

The log states which applies, for example `Rulesets from config file: protect-main, protect-release-tags`.

**`[repository]`, `[security]` and `[actions]` merge key by key.** Your value wins.

- Only include what differs.
- Commenting out or deleting a line gives you the default. It does not switch the feature off.
- Lists are replaced, not merged.

An unknown section or key stops the run before anything is written.

### Syntax

```ini
# Comments go on their own lines.
[repository]
owner = example-org
allow_forking = false

[ruleset "protect-main"]
rules = deletion, non_fast_forward, pull_request
```

Booleans are `true` or `false`. A space followed by `#` or `;` starts a comment, so values cannot contain that sequence.

### `[repository]`

A blank value leaves the setting as it is on GitHub.

| Key | Default | Values and notes |
|---|---|---|
| `owner` | blank | Organisation. Required here or with `--owner` |
| `name` | blank | Repository. Required here or with `--repo` |
| `create_if_missing` | `false` | Creates the repository with an initial commit |
| `visibility` | `private` | `private`, `internal`, `public`. Blank creates a private repository |
| `change_visibility` | `false` | Must be `true` to change the visibility of an existing repository |
| `description` | blank | Free text |
| `default_branch` | `main` | The branch must already exist |
| `allow_forking` | `false` | Boolean |
| `has_issues` | `false` | Boolean |
| `has_wiki` | `false` | Boolean |
| `has_projects` | `false` | Boolean |
| `has_discussions` | `false` | Boolean |
| `allow_squash_merge` | `true` | At least one merge method must be `true` |
| `allow_merge_commit` | `false` | Boolean |
| `allow_rebase_merge` | `false` | Boolean |
| `allow_auto_merge` | `false` | Boolean |
| `allow_update_branch` | `true` | Offers to update pull request branches that are behind |
| `delete_branch_on_merge` | `true` | Boolean |
| `squash_merge_commit_title` | `PR_TITLE` | `PR_TITLE`, `COMMIT_OR_PR_TITLE` |
| `squash_merge_commit_message` | `PR_BODY` | `PR_BODY`, `COMMIT_MESSAGES`, `BLANK`. Needs a title |

### `[security]`

| Key | Default | Values and notes |
|---|---|---|
| `vulnerability_alerts` | `true` | Dependabot alerts. Blank leaves them as they are |

### `[actions]`

| Key | Default | Values and notes |
|---|---|---|
| `manage` | `true` | `false` leaves all Actions settings alone |
| `allowed_actions` | `selected` | `all`, `local_only`, `selected` |
| `sha_pinning_required` | `true` | Actions must be referenced by full commit SHA |
| `github_owned_allowed` | `true` | Used when `selected` |
| `verified_allowed` | `false` | Used when `selected` |
| `patterns_allowed` | `aws-actions/configure-aws-credentials@*` | Used when `selected`. Blank means an empty list |
| `default_workflow_permissions` | `read` | `read`, `write` |
| `can_approve_pull_request_reviews` | `false` | Boolean |

### `[teams]`

One line per team: `team-slug = permission`.

Permissions are `pull`, `triage`, `push`, `maintain` and `admin`. No teams are set by default.

Teams belong to the organisation. This section only sets an existing team's permission on this repository. The script does not create teams or change their members, because a membership change applies to every repository the team can access.

To add someone (needs organisation owner or team maintainer):

```bash
gh auth refresh -s admin:org
gh api -X PUT orgs/ORG/teams/TEAM_SLUG/memberships/USERNAME -f role=member
```

This fails for teams synchronised from an identity provider. Change the group there instead.

### `[ruleset "name"]`

The name identifies the ruleset on GitHub. A key you leave out or set to blank takes the fallback below, which is not always the value used by the default ruleset.

| Key | Fallback | Values and notes |
|---|---|---|
| `enabled` | `true` | `false` makes the script skip this ruleset |
| `target` | `branch` | `branch`, `tag`, `push` |
| `enforcement` | `active` | `active`, `disabled`, `evaluate` |
| `include` | none | Ref patterns. Required for `branch` and `tag` |
| `exclude` | none | Ref patterns |
| `bypass_teams` | none | `team-slug` or `team-slug:mode` |
| `bypass_users` | none | `username` or `username:mode`. Logs a warning on each run |
| `rules` | none | Required. See below |
| `required_approving_review_count` | `1` | Whole number |
| `dismiss_stale_reviews_on_push` | `true` | Boolean |
| `require_code_owner_review` | `false` | Boolean |
| `require_last_push_approval` | `true` | Boolean |
| `required_review_thread_resolution` | `true` | Boolean |
| `allowed_merge_methods` | `squash` | `merge`, `squash`, `rebase` |
| `strict_required_status_checks` | `true` | Branch must be up to date before merging |
| `status_checks` | none | Workflow job names. While blank, the rule is left out |
| `status_check_integration_id` | any source | `15368` is GitHub Actions |
| `restricted_file_extensions` | none | For `file_extension_restriction` |
| `restricted_file_paths` | none | For `file_path_restriction` |
| `max_file_size_mb` | none | For `max_file_size` |
| `max_file_path_length` | none | For `max_file_path_length` |

| Target | Available rules |
|---|---|
| `branch`, `tag` | `creation`, `update`, `deletion`, `non_fast_forward`, `required_linear_history`, `required_signatures`, `pull_request`, `required_status_checks` |
| `push` | `file_extension_restriction`, `file_path_restriction`, `max_file_size`, `max_file_path_length` |

`pull_request` and `required_status_checks` are intended for branch rulesets.

Prefer `bypass_teams` to `bypass_users`. A named user keeps the bypass until someone edits the file and runs it again, while team membership is managed in one place.

Bypass modes are `pull_request` (branch only, and the branch default), `always` (the default elsewhere) and `exempt`.

## Default rulesets

Applied only when your file has no `[ruleset]` section. To change one, copy all of them from `--print-defaults` into your file and edit.

| Ruleset | Protects | Effect |
|---|---|---|
| `protect-main` | Default branch | Pull request with 2 approvals, code owner review, signed commits, linear history, squash only, no deletion or force push |
| `protect-release-tags` | `v*` tags | No moving, deleting or force pushing |
| `block-sensitive-files` | All pushes | Blocks key, certificate store, state and zip files, and files over 5 MB |

Two points catch people out.

Code owner review does nothing until the repository has a `CODEOWNERS` file, which this script does not create.

Every contributor needs commit signing. With SSH keys:

```bash
git config --global gpg.format ssh
git config --global user.signingkey ~/.ssh/id_ed25519.pub
git config --global commit.gpgsign true
```

Then add the public key to GitHub as a signing key.

## What the script changes and leaves alone

| Item | Behaviour |
|---|---|
| Settings in the configuration | Manual changes are overwritten |
| Rulesets in the configuration | Rules and bypass list are replaced to match |
| Rulesets not in the configuration | Left alone, with a `[WARN]` |
| Rulesets whose section is skipped | Left alone, with a `[WARN]` |
| Renamed ruleset | A new one is created. Delete the old one by hand |
| Removed ruleset section | Nothing is deleted from GitHub. To switch one off, keep the section with `enforcement = disabled` |
| Removed team line | The team keeps its access |
| Organisation rulesets | Not read or changed |
| Files in the repository | Not changed |

## Rulesets created by hand

A ruleset on the repository that the script does not manage is left alone and reported:

```
[WARN] Ruleset "hand made" exists on the repository but is not in the config. Left unchanged.
```

That covers rulesets missing from your file, those with `enabled = false`, and push rulesets on repositories that cannot use them. Matching is by name. A hand made ruleset with the same name as one in your file is overwritten.

To keep a copy for review, add `--export-unmanaged`. It combines with `--dry-run`, which leaves GitHub untouched:

```bash
./gh-repo-baseline.sh -c .github/repo-baseline.ini --dry-run --export-unmanaged .github/rulesets
```

Each ruleset is written to `<name>.json`, with characters other than letters, digits, `.`, `_` and `-` replaced. Running again overwrites the file if the ruleset has changed, so keep the directory under version control. Files for rulesets since deleted from GitHub are not removed.

## Rulesets from files

To bring an exported ruleset under management, point a section at it:

```ini
[ruleset "hand made"]
source = rulesets/hand-made.json
```

- The path is relative to the config file.
- The section name must match the `name` in the file.
- `enabled` is the only other key allowed. `--enforcement` still applies.
- It counts as a ruleset section. If your file had none before, copy in the default rulesets you want to keep, or they stop being applied.

The file is sent to GitHub as written, apart from removing a byte order mark, tidying whitespace and any `--enforcement` override. It is sent only when it differs from GitHub's copy.

If it differs only in key order, or omits values that GitHub fills in, you get a `[WARN]` that GitHub stored no change, and it is sent again on every run. Export it again to stop that. A dry run cannot tell those cases apart and reports an update.

Without `jq` the script cannot check the file first. It asks before going ahead. With no terminal, such as in a pipeline, it stops unless you pass `--accept-unverified`. GitHub still rejects anything invalid.

The files hold numeric IDs for teams, users and apps. Check `bypass_actors` before using one in another organisation.

## Whole repository as JSON

Capture a repository, then apply the same settings to another:

```bash
./gh-repo-baseline.sh -o example-org -r lza-config-preprod --export-config lza.json
./gh-repo-baseline.sh -c lza.json -r lza-config-prod --dry-run
```

`-o` and `-r` override the names in the file, so there is no need to edit them. To create the target if it is missing, add `"create_if_missing": true` under `repository`.

```json
{
  "repository": { "owner": "example-org", "name": "lza-config-preprod", "has_wiki": false },
  "security": { "vulnerability_alerts": true },
  "actions": { "manage": true, "allowed_actions": "selected" },
  "teams": { "platform-engineers": "push" },
  "rulesets": [
    {
      "bypass_actors": [],
      "conditions": { "ref_name": { "exclude": [], "include": ["~DEFAULT_BRANCH"] } },
      "enforcement": "active",
      "name": "protect-main",
      "rules": [ { "type": "deletion" } ],
      "target": "branch"
    }
  ]
}
```

- Keys match the INI sections. Rulesets use GitHub's own format.
- A missing setting takes the built-in default, as with INI.
- With no `rulesets` key, the default rulesets apply. `"rulesets": []` means none.

The export does not capture everything:

- Only the settings this script manages. Not secrets, variables, environments, webhooks, collaborators added by name, or files.
- Organisation rulesets are left out.
- A team with a custom repository role is exported as the nearest built-in role. Applying the file would lower it to that role.
- A blank description is not copied.

## Logs

Output goes to the terminal and to a file at the same time:

```
logs/gh-repo-baseline_YYYYMMDD-HHMMSS_PID.log
```

Every entry has the same shape, in UK time:

```
2026-12-17T10:15:30+0000 [INFO] Unchanged: repository settings
2026-12-17T10:15:31+0000 [WARN] Ruleset "old-rules" exists on the repository but not in the config. Left unchanged.
2026-12-17T10:15:32+0000 [INFO] Summary: changed=1 unchanged=13 failed=0 warnings=1
```

A dry run reports `would_change` in place of `changed`.

```bash
grep -E '\[(WARN|ERROR)\]' logs/*.log
```

Add `logs/` to `.gitignore` if you run the script from inside a repository.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | A change failed, or the repository could not be read or created |
| 2 | Bad option or configuration. Nothing was changed |
| 3 | Missing prerequisite or permission, or the repository is archived |
| 130 | Interrupted |

After a failure, fix the cause and run again. Completed changes are detected and skipped.

## Troubleshooting

| Message or symptom | Action |
|---|---|
| `'gh' was not found` | Install the GitHub CLI and check it is on your `PATH` |
| `gh is not authenticated` | Run `gh auth login`, with `--hostname` for Enterprise hosts |
| `was not found, or you cannot see it` | Check the names and your access, or set `create_if_missing = true` |
| `Admin permission on ... is required` | Ask for admin on the repository |
| `unknown key` | Check the spelling against the tables above |
| `rules is empty` or `include is required` | Write the ruleset out in full. It inherits nothing |
| `cannot find bypass team` | Create the team or correct the slug |
| Ruleset fails with HTTP 403 or 422 | Check your GitHub plan supports it. `enabled = false` skips it |
| Repository settings fail, mentioning forking | Organisation policy controls it. Set `allow_forking =` (blank) |
| Actions settings fail with HTTP 409 | An organisation policy may be overriding them. Set `manage = false` |
| `exists 2 times` | Delete the duplicate ruleset in GitHub |
| `bad interpreter` or `$'\r'` errors | The script has Windows line endings: `sed -i 's/\r$//' gh-repo-baseline.sh` |

For the last item, `*.sh text eol=lf` in `.gitattributes` stops it recurring. On macOS, `sed -i` needs an empty argument: `sed -i ''`.
