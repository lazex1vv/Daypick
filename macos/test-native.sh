#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d "${TMPDIR:-/tmp}/daypick-native-tests.XXXXXXXX")"
cp tests/Fixtures/legacy-workspace.json "$temp/workspace.json"
base64 -D -i tests/Fixtures/legacy-backup.base64 -o "$temp/reference.enc"
gzip -dc tests/Fixtures/migration.jsonl.gz > "$temp/migration.jsonl"
gzip -dc tests/Fixtures/commands.jsonl.gz > "$temp/commands.jsonl"
gzip -dc tests/Fixtures/merges.jsonl.gz > "$temp/merges.jsonl"
xcrun swiftc -swift-version 5 -D DAYPICK_TEST_FIXTURES macos/Core/*.swift macos/WorkspaceStorage.swift macos/Git.swift macos/Updates/Version.swift macos/Updates/GitHubUpdate.swift macos/Native/Store.swift macos/Native/BoardReflow.swift macos/Native/GraphSpacing.swift macos/Native/RepositorySync.swift macos/Native/StorySync.swift macos/Native/RepositoryPeople.swift macos/Native/GitHubCredentials.swift macos/Native/InvitationInbox.swift macos/Native/Vault.swift macos/Native/AvatarCache.swift tests/AvatarCacheTests.swift tests/StorageTests.swift tests/CommandReplayTests.swift tests/MigrationTests.swift tests/NativeTests.swift -o "$temp/tests"
"$temp/tests" "$temp"
git init --quiet --bare "$temp/sync.git"
git init --quiet --bare "$temp/team.git"
git init --quiet --bare "$temp/leave.git"
git init --quiet --bare "$temp/multi-A.git"
git init --quiet --bare "$temp/stories.git"
git init --quiet --bare "$temp/invited.git"
git init --quiet --bare "$temp/oauth.git"
git init --quiet --bare "$temp/multi-B.git"
for repo in association-{0,1,2,3}; do
  git init --quiet --bare "$temp/$repo.git"
done
xcrun swiftc -swift-version 5 -D DAYPICK_TEST macos/Core/*.swift macos/WorkspaceStorage.swift macos/Git.swift macos/Updates/Version.swift macos/Updates/GitHubUpdate.swift macos/Native/Store.swift macos/Native/RepositorySync.swift macos/Native/StorySync.swift macos/Native/RepositoryPeople.swift macos/Native/GitHubCredentials.swift macos/Native/InvitationInbox.swift macos/Native/Vault.swift tests/LegacySyncFixtures.swift tests/RepositorySyncTests.swift tests/InvitationInboxTests.swift tests/GitHubOAuthTests.swift tests/MultiRepositoryTests.swift tests/StoryUpdateTests.swift -o "$temp/repository-sync"
"$temp/repository-sync" "$temp"
test "$(git --git-dir="$temp/sync.git" ls-tree --name-only daypick-sync)" = daypick.enc

# Bundle translations next to this executable only. The migration fixtures keep their source language.
mkdir "$temp/localization"
cp -R macos/Resources/*.lproj "$temp/localization/"
xcrun swiftc -swift-version 5 macos/Core/*.swift macos/WorkspaceStorage.swift macos/Git.swift \
  tests/LocalizationTests.swift -o "$temp/localization/language-tests"
"$temp/localization/language-tests"
