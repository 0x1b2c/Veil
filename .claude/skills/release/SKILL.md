---
name: release
description: Release a new version of Veil — bump version, write release notes, create annotated tag, and push to trigger CI. Use when the user says "发布", "release", or "/release 0.5".
allowed-tools: Bash(git:*) Bash(just:*) Bash(gh:*) Read Edit
---

# Release a New Version

## Arguments

Required: version number (e.g., `/release 0.5`).

## Procedure

1. If no version number is provided, ask the user and stop
2. Verify the working tree is clean (`git status`). If there are uncommitted changes, warn the user and stop
3. Collect all commits since the last tag:
   ```
   git log $(git describe --tags --abbrev=0)..HEAD --oneline
   ```
4. Write release notes from those commits:
   - User-visible features and fixes only — skip internal refactoring, CI changes, code cleanup
   - One line per item, starting with `- `
   - English, concise, describes what changed from the user's perspective
   - Features first, then fixes (prefix fixes with "Fix")
5. Show the release notes to the user and **wait for confirmation** before proceeding
6. Write the confirmed bullet list to a temp file and call `just release` to atomically bump `MARKETING_VERSION`, commit, and create the annotated tag in one step. The tag message is **only** the bullet list, with no title line, because the CI release job sets the GitHub Release title to `Veil v<version>` automatically:
   ```
   notes_file=$(mktemp -t veil-release-notes)
   cat > "$notes_file" <<'NOTES'
   <bullet list>
   NOTES
   just release <version> "$notes_file"
   rm -f "$notes_file"
   ```
7. Verify the tag commit is exactly HEAD before pushing — catches any drift between the pbxproj bump commit and the tag:
   ```
   [ "$(git describe --tags --exact-match HEAD)" = "v<version>" ] || { echo "ERROR: HEAD is not the v<version> tag commit"; exit 1; }
   ```
8. Push:
   ```
   git push origin master --tags
   ```
   CI builds a universal binary, packages `Veil.zip` and `Veil-default-editor.zip`, and creates the GitHub Release.
9. Wait for CI to finish, then update both Homebrew casks:
   - Wait for the release workflow to complete:
     ```
     gh run watch -R 0x1b2c/Veil $(gh run list -R 0x1b2c/Veil -w Build --limit 1 --json databaseId -q '.[0].databaseId')
     ```
   - Download both release zips into a temporary directory and compute their SHA256 hashes:
     ```
     tmp=$(mktemp -d)
     gh release download v<version> -R 0x1b2c/Veil -p Veil.zip -p Veil-default-editor.zip -D "$tmp"
     shasum -a 256 "$tmp/Veil.zip" "$tmp/Veil-default-editor.zip"
     rm -rf "$tmp"
     ```
   - Update both `homebrew-veil/Casks/veil.rb` (with `Veil.zip`'s sha256) and `homebrew-veil/Casks/veil-default-editor.rb` (with `Veil-default-editor.zip`'s sha256) to the new version and hashes
   - Commit and push the homebrew-veil repo:
     ```
     git -C homebrew-veil commit -am "Update to v<version>"
     git -C homebrew-veil push
     ```
10. Show the release URL: `https://github.com/0x1b2c/Veil/releases/tag/v<version>`

## Release notes examples

Good (user perspective, concise):

```
- Metal GPU-accelerated grid rendering
- Title bar colors adapt to neovim colorscheme
- Fix CJK double-width characters partially covered on cursor line
```

Bad (implementation details, commit-style):

```
- Add MetalRenderer.swift with vertex buffer and glyph atlas
- Update WindowController.swift to cache fg/bg in UserDefaults
- fix: resolve overlay rendering issue
```

## Critical constraints

- **NEVER** proceed past step 5 without user confirmation of the release notes
- **NEVER** force push
- Tag message must NOT contain a title line — the CI workflow's `name: Veil ${{ github.ref_name }}` handles the GitHub Release title
- **NEVER** use `cd <dir> && git ...` — use `git -C <dir>` instead
