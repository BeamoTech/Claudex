# Claude Code and Codex skills

Claudex automatically makes existing Claude Code and Codex skills available in
ordinary GPT backed sessions. Source skills are never moved, rewritten, or
deleted. Claudex creates a private compatibility view under
`~/.config/claudex/skill-bridge` for each project and passes that view to
Claude Code with its native skill discovery interface.

## Discovered locations

| Ecosystem | Locations available inside Claudex |
| --- | --- |
| Claude Code personal | `~/.claude/skills/*/SKILL.md`, including skills directory plugins |
| Claude Code legacy personal commands | `~/.claude/commands/*.md` |
| Claude Code project | `.claude/skills` and `.claude/commands`, discovered natively by Claude Code |
| Claude Code plugins | Enabled user, managed, and matching project plugin installations |
| Codex personal | `~/.agents/skills/*/SKILL.md` |
| Codex legacy/custom home | `$CODEX_HOME/skills/*/SKILL.md` |
| Codex bundled/system | `$CODEX_HOME/skills/.system/*/SKILL.md` |
| Codex project | `.agents/skills` and legacy `.codex/skills` from the launch directory through the Git repository root |
| Codex admin | `/etc/codex/skills` on Unix or `%ProgramData%\OpenAI\Codex\skills` on Windows, beside the Codex system `config.toml` |
| Codex plugins | Skills from installed and enabled Codex plugins, including Claude format plugins installed through Codex |

Set `CLAUDEX_CLAUDE_CONFIG_DIR` when the normal Claude profile is not
`~/.claude`. Set `CLAUDEX_SKILL_EXTRA_DIRS` to an OS path list of additional
Agent Skills directories.

Claude locations hold one skill per folder directly below the root. Codex
locations are searched like Codex searches them: a skill may sit in nested
category folders up to six levels below the root, a skill folder may hold
further skills of its own, hidden folders whose names start with `.` are
skipped, and a `SKILL.md` that is itself a symbolic link is ignored (a linked
skill folder still counts). A Codex skill is named by its frontmatter `name`,
or by its folder when the name is missing, and a name over 64 characters is
rejected. A `SKILL.md` placed directly in a discovery root is ignored with a
diagnostic (see [differences from Codex](#differences-from-codex)). Only an
entry of `CLAUDEX_SKILL_EXTRA_DIRS` or a plugin skill path may name a single
skill folder that holds `SKILL.md` itself.

Codex bundled skills in `$CODEX_HOME/skills/.system` are left out when the
Codex system, user, or trusted project config sets `[skills.bundled]`
`enabled = false`, as in Codex.

Claude Code downloads skills enabled for a claude.ai account into
`~/.claude/skills/synced/` and loads them only when you sign in with that
account. Claudex sessions are not signed in to claude.ai, so that folder is
never bridged, and like Claude Code the bridge never treats a folder named
`synced` as a skill.

Codex plugins are read without running the Codex CLI, which can take minutes
on a cold start. A plugin counts as installed when the Codex system, user, or
trusted project config has a `[plugins."<name>@<marketplace>"]` entry and its
content exists below `$CODEX_HOME/plugins/cache/<marketplace>/<name>/`. It is
enabled unless the entry sets `enabled = false`; an entry without `enabled`
follows `[plugins._default]`, and `[features] plugins = false` turns every
Codex plugin off. When several version folders exist, Claudex uses the one
Codex loads: `local` when present, otherwise the highest version. Plugins
installed through a ChatGPT account, such as the `openai-curated-remote`
marketplace, are not bridged: Codex fetches that installed list and its
enabled state from the account at runtime and never stores it locally, so
Claudex cannot tell which cached copies the account still enables.

A Codex plugin manifest is read from `.codex-plugin/plugin.json`, then
`.claude-plugin/plugin.json`, then `.cursor-plugin/plugin.json`, and Codex
reads all three the same way. Its `skills` value, a string or a list of
strings, replaces the default `skills/` folder. Each path must start with
`./`, must not be `./` alone or contain `..`, and must stay inside the plugin;
other paths are reported and ignored, and when none remains the default
`skills/` folder is used. A `skills` value of another type is ignored. Skills
in `.codex-plugin/migrated-command-skills` are included when that folder
exists. Plugin skills are named `plugin:skill` after the manifest `name`. A
`commands/` folder is bridged only from a `.claude-plugin` manifest; Codex
offers the commands of its own plugins as `migrated-command-skills`.

## Codex instructions

Claudex also snapshots the Codex instruction chain into the compatibility
overlay's `CLAUDE.md`. It selects `AGENTS.override.md` when non empty, otherwise
`AGENTS.md`, first from `CODEX_HOME` and then once per directory from the Git
repository root down to the launch directory. The resulting order matches
Codex: global guidance comes first and instructions closest to the launch
directory come last, so later guidance can override earlier guidance.

The combined snapshot uses Codex's effective `project_doc_max_bytes` setting
(32 KiB by default) and remains valid UTF-8 when a source must be truncated.
Claudex accumulates guidance in Codex order, from global through repository root
to the launch directory, and stops adding instruction files when the configured
combined limit is reached. Effective `project_doc_fallback_filenames` are used
after `AGENTS.override.md` and `AGENTS.md`. A project `.codex/config.toml` is
applied only when Codex has explicitly trusted the project with
`[projects."<path>"] trust_level = "trusted"` in its system or user config; a
repository with no entry is treated as untrusted, as Codex does. The entry may
name the folder holding `.codex`, the repository root, or, for a linked Git
worktree, the main repository root where Codex saves it. Keys are compared as
written, ignoring letter case only on Windows. When Codex marks the project
`untrusted`, its `AGENTS.md` files are not bridged either. An instruction file
whose name or target looks like a credential store, such as `.env`, is never
copied into the snapshot. Selected instruction
paths and full source digests
participate in the content addressed generation, so edits create a new
immutable view without rewriting the source. Project instruction symlinks must
stay inside the repository, global instruction symlinks must stay inside
`CODEX_HOME`, and unsafe or unreadable inputs are skipped with a diagnostic in
`claudex skills`. Set `CLAUDEX_INSTRUCTION_BRIDGE=off` to disable only this
instruction snapshot.

## Invocation and compatibility

Claudex publishes each valid standalone bridged skill for Claude Code's native
`/skill-name` invocation path. It preserves compatible frontmatter and support
files for Claude Code to interpret, including argument substitution,
`${CLAUDE_SKILL_DIR}`, dynamic context, allowed tools, skill hooks, model pins,
and `context: fork` when those features are present. Claudex does not emulate
those runtime features itself, so behavior still depends on the installed
Claude Code version and on the skill being valid for that runtime. This applies
equally to skills installed in Claude Code and skills imported from Codex.
Plugin skills retain their `/plugin-name:skill-name` namespace. Codex style
`$skill-name` and `$plugin-name:skill-name` references are resolved by an
isolated, size bounded `UserPromptSubmit` compatibility hook for both Claude
and Codex sources, including skills whose Codex policy disables implicit
invocation. The hook stays within Claude Code's 10,000-character direct context
limit and points to the complete immutable skill directory whenever an
individual skill must be truncated. Use `/skill-name arguments` when a Claude
skill depends on Claude specific argument substitution or invocation metadata;
use `$skill-name` as the Codex style instruction reference. Set
`CLAUDEX_SKILL_DOLLAR_REFERENCES=off` to disable only that hook. Run
`claudex skills` outside a session to list the exact aliases, sources,
compatibility plugins, and model mappings for the current project.

When an imported plugin contains exactly one skill and its plugin and skill
names match, Claudex also publishes the natural unqualified form. For example,
`/frontend-design` is a shortcut for
`/frontend-design:frontend-design`. If a native or standalone skill already
owns that unqualified name, Claudex omits the shortcut and keeps only the safe
namespaced form. A renamed collision such as
`/imported-frontend-design:frontend-design` receives the matching
`/imported-frontend-design` shortcut, so the namespace form shown to the model
is also a valid invocation.

Both products implement the open Agent Skills `SKILL.md` format, so skill
instructions, scripts, references, assets, and relative paths stay intact.
Claudex applies only the compatibility adaptations that are necessary:

- Codex `agents/openai.yaml` with `policy.allow_implicit_invocation: false`
  becomes Claude Code `disable-model-invocation: true` while explicit
  invocation remains available.
- Claude skill model pins using Opus, Fable, Best, Sonnet, or Haiku family IDs,
  including `[1m]` selectors, map to Astra, Astra, Astra, Sol, or Luna for bridged
  personal, legacy command, and plugin sources. Native project skills remain
  source exact; Claudex's Claude family runtime aliases still route their
  requests through the Codex/OpenAI gateway.
- Legacy Claude command Markdown is exposed as a skill without changing the
  original file.
- On Windows, the bundled `/usage-limit` skill uses native PowerShell syntax;
  Unix installations use Bash.

Claude only frontmatter stays native when Claude Code understands it. Codex's
optional `agents/openai.yaml` interface metadata and dependency declarations
remain alongside the skill. A dependency still needs its corresponding tool,
MCP server, app, binary, or account authorization to be installed and enabled;
the skill bridge does not fabricate external services.

## Collisions and updates

For Claude skills, the frontmatter `name` is the identity and the folder name
is the default, as in Claude Code. For Codex skills, the required frontmatter
`name` is the identity. When imported sources collide, the highest priority
imported source keeps the short alias and every source also receives a
deterministic qualified alias such as `/claude-name`, `/codex-name`, or
`/codex-legacy-name`.

An imported skill never shadows or duplicates a skill Claude Code loads
natively. Claude Code classifies compatibility views supplied through
`--add-dir` as additional directory skills, and documents that such a skill
sharing a name with another skill only runs under a prefixed name while the
enterprise, personal, or project skill keeps the plain name. Claudex therefore
reserves every native name: skills and commands in the Claudex managed
isolated profile, managed skills and commands in `.claude` below the Claude
Code administrator folder (`C:\Program Files\ClaudeCode` on Windows,
`/Library/Application Support/ClaudeCode` on macOS, `/etc/claude-code` on
Linux), and project `.claude/skills` and `.claude/commands` from the launch
directory up to the repository root. A native skill reserves both its folder
name and its frontmatter `name`. An imported skill with a reserved name,
including your own personal Claude skill when the project has one with the
same name, receives only its qualified alias, so `/name` always runs the native
skill exactly as it would in Claude Code. Plugin namespaces remain separate.
`claudex skills` shows the resolved mapping rather than silently dropping
either skill.

Native plugin namespace reservations follow the same scope rules as plugin
loading. User and managed plugins apply everywhere. Project and local plugins
reserve a namespace only in their matching project, and disabled plugins do
not reserve it. This prevents a plugin used in one repository from forcing an
unrelated imported plugin to use an `imported-` prefix elsewhere.

The bridge recomputes discovery on every launch and creates a hard bounded,
content addressed snapshot. Every launch marks the generation it uses as
recently used. The eight most recently used generations per project are kept,
along with any generation used in the last 24 hours, under a global emergency
cap. Nothing tracks live sessions, so a session that runs longer than a day
while newer snapshots are published can still lose its snapshot. Staging
directories are removed after 24 hours, or beyond the newest eight once they
are an hour old, so a launch that is still writing one keeps it. Scripts,
references, assets, executable bits, and
metadata all participate in the fingerprint, so an active session cannot
change underneath the user. Source trees are never linked into the runtime
view. Escaping symlinks, special files, private keys, credential files (also
when reached through a symlink), and
unreasonably large trees are rejected without blocking other skills. One
snapshot holds every bridged skill, so it has its own larger bounds of 32,768
files and 512 MiB. When all bridged skills together would exceed them, skills
are admitted in precedence order and any skill that does not fit is left out
with a warning naming it; the launch itself never fails because of the total
size. Each launch fully verifies the snapshot it uses and the last known good
snapshot of the project; cleanup checks only the manifest of other snapshots,
which are verified in full before any later use. Codex
[skill rules](#codex-skill-rules), Claude `skillOverrides` states (`on`, `name-only`, `user-invocable-only`, and `off`),
`defaultEnabled`, disabled plugins, and project plugin scope are respected.
Published generations are structurally validated before cache or reuse of the
last known good version, and policy changes receive distinct generations so fallback never
crosses a compatibility policy boundary.
Existing plugin packages are never loaded wholesale: Claudex copies only their
validated skill content into generated plugins and strips plugin manifests,
hooks, MCP configuration, agents, settings, and nested component roots from a
plugin root skill. Legacy Claude plugin commands, including direct Markdown
component paths, are adapted into inert namespaced skills; their source plugin
runtime is never activated. Manifests of Claude Code plugins follow Claude
Code's documented rules: a `skills` value adds to the default `skills/` folder and may be `.` for
the plugin root, while a `commands` value replaces the default `commands/`
folder (list `./commands/` explicitly to keep it). A `commands` object map is
bridged under each configured command name when the entry names a `source`
file; an inline `content` command is reported and not bridged.

## Codex skill rules

Claudex applies `[[skills.config]]` rules from the Codex user config
(`$CODEX_HOME/config.toml`) the way Codex does; Codex never reads them from
system or project config files.

- A rule selects a skill by `path` or by `name`, never both; a rule with both
  or neither is ignored.
- `path` names the skill's `SKILL.md` file. A path to the skill folder
  selects nothing, and `claudex skills` reports it. `~` and paths relative to
  the config folder are resolved.
- `name` must equal the skill name exactly, including letter case. A plugin
  skill is matched by its qualified name, such as `github:yeet`.
- When several rules select one skill, the last one decides, so a later
  `enabled = true` turns a skill back on.
- Rules are read from `[[skills.config]]` tables, a top level
  `skills.config = [...]` array, or `config = [...]` inside `[skills]`.
- A rule without a boolean `enabled`, a `path` or `name` that is not a
  string, or a `[skills.bundled]` `enabled` that is not a boolean makes Codex
  reject the whole `[skills]` table: every rule in the file is then ignored
  and bundled skills stay on.

Rules passed to a single Codex run with `codex -c` do not exist outside that
run, so they do not affect Claudex.

## Differences from Codex

These differences are intentional:

- **A `SKILL.md` directly in a discovery root.** Codex treats it as a skill.
  Claudex ignores it with a diagnostic, because bridging it would copy the
  whole root, with every other skill in it, as one skill.
- **Agent Plugins.** A plugin whose root `plugin.json` declares the
  `agent-plugins.org` schema is not bridged yet; Codex plugins with
  `.codex-plugin`, `.claude-plugin`, or `.cursor-plugin` manifests are.
- **Plugin folders inside ordinary skill roots.** Codex prefixes skills that
  sit below a plugin manifest inside a skill root with that plugin's name.
  Claudex bridges them under their plain names; installed plugins keep their
  `plugin:skill` names.
- **Links that leave a project or plugin.** Claudex skips a project or plugin
  skill reached through a link that points outside the repository or the
  plugin. Codex follows such links.
- **Precedence of admin and bundled skills.** When an admin skill and a
  bundled skill share a name, the admin skill keeps the plain alias and the
  bundled one gets a qualified alias. Both stay available.
- **Claude Code under WSL.** Claude Code in WSL reads administrator policy
  from `/etc/claude-code`, which Claudex reads too. When an administrator
  turns on `wslInheritsWindowsSettings`, Claude Code also reads the Windows
  policy; point `CLAUDEX_CLAUDE_MANAGED_SETTINGS_FILE` and
  `CLAUDEX_CLAUDE_MANAGED_SKILLS_DIR` at the Windows copies under
  `/mnt/c/Program Files/ClaudeCode` to match it.

## Runtime components and opt outs

`claudex skills` reports MCP, app, hook, agent, language server, and settings
components that exist beside an imported skill as source runtime that was not
activated. This makes an integration requirement visible without starting a
server, trusting a hook, authorizing an account, or exposing another harness's
credentials. Use `claudex codex` or `claudex claude` when the workflow needs
the source plugin's native runtime, or pass an explicit Claude
`--mcp-config` when that is the intended configuration.

Use these opt outs only when isolation is more important than sharing:

```text
CLAUDEX_SKILL_BRIDGE=off
CLAUDEX_SKILL_PLUGINS=off
CLAUDEX_SKILL_DOLLAR_REFERENCES=off
CLAUDEX_INSTRUCTION_BRIDGE=off
```

Direct `--claude-chrome`, `--bare`, `--safe-mode`, and maintenance commands do
not receive the compatibility overlay. Direct Chrome already uses the normal
Claude profile; bare and safe modes intentionally suppress Claudex additions.
