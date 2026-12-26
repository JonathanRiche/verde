# Good tests

These 55 tests caught a real mistake in Verde, or fail without the fix for one, between 26 November and
26 December 2026. Don't delete or weaken one without a test that catches the same mistake.

The list comes from CI logs and from local agent sessions. A test that isn't here is not a bad test: it only
means that nothing in those 30 days showed it catching a product mistake.

## Caught a fault in code that already had this test

- New phone requests were added without being put on the list paired devices are allowed to use.  
  `packages/client_core/src/allowlist_test.zig`
  - `every RPC the core can send has a paired-device allowlist entry`
- A one-letter name produced a valid 10-character link name that Verde wrongly rejected.  
  `packages/client_core/src/manage_test.zig`
  - `links_open rejects invalid slugs, missing scope and incomplete results`
- The hosted database rejected a zero character in lock names, so linking a computer always failed.  
  `packages/connect_control_plane/test/integration/postgres.test.ts`
  - `concurrent idempotent challenge and link operations return one durable record`
- A rewritten database query for companion decisions failed, so open decisions couldn't be read.  
  `packages/desktop/src/daemon/companion_decisions.zig`
  - `companion decisions: unanswered A, intervening B/C, restart, reminder, late answer, exactly-once continuation`
- A rewritten database query for companion decisions failed, so listing and snoozing decisions broke.  
  `packages/desktop/src/daemon/companion_decisions.zig`
  - `companion decisions: parallel items grouping, snooze, dismiss, quiet hours, notification settings, and scoping`
- A change to the workspace list leaked memory on every call; it was reverted.  
  `packages/desktop/src/terminal/sessionizer.zig`
  - `durable reads decode canonical and historical daemon chat role codes`
  - `workspace origin is captured on upsert and bind, refreshed on manifest.get, and carried by core.snapshot`
  - `workspace.attach creates the caller's workspace, is idempotent, and aliases a second id for the same folder`
- When saving the chosen computer failed, the app didn't switch back to the previous one.  
  `packages/mobile_android/app/src/test/java/dev/verdeai/app/HostsScreenTest.kt`
  - `failedSelectionWritePreservesActiveHost`
- A new security check would have refused every phone request sent without extra details.  
  `packages/web_app/src/http.zig`
  - `paired gateway forwards structured questions for every pairing preset`
- A screen reader announced the iPhone's Agents button by its icon name, "person.2".  
  `packages/mobile_ios/Tests/CompanionNavigationTests.swift`
  - `testCompanionKeepsItsPlaceFromChatToItsOwnChatOnPhone`

## Caught a fault within about a day of being written

- The Needs-you tab crashed the app when no project was open.  
  `packages/desktop/src/ui/needs_you_view.zig`
  - `desktop questions filter companion tabs and badge without exposing crew blockers or duplicate decisions`
- The narrow side panel handled tabs that didn't fit wrongly, and its header grew taller than its space.  
  `packages/desktop/src/ui/side_panel.zig`
  - `companion inspector tab model keeps every destination and keyboard target`
- Opening a companion's notification with the app closed showed a plain chat instead of the companion.  
  `packages/mobile_android/app/src/test/java/dev/verdeai/app/CompanionDockNavigationTest.kt`
  - `aNotificationForACompanionsOwnChatOpensItsCompanionNotAPlainChat`
- Android didn't recognise the full names of skill tools, so 'Updated a skill' notes never appeared.  
  `packages/mobile_android/app/src/test/java/dev/verdeai/app/CompanionSkillsTest.kt`
  - `skillToolCallsProduceSelfChipsLinkedToSkills`
- At startup, saved computers were restored before their connection session had started.  
  `packages/mobile_ios/Tests/CompanionNavigationTests.swift`
  - `testDraftTranscriptAndTabsSurviveSizeClassChanges`

## Caught a slip in new code while it was being written

- Log text in a bug report draft could still contain @names, which GitHub would notify.  
  `packages/desktop/src/bug_report/workflow.zig`
  - `bug report workflow sends only redacted data to the provider and saves the reviewed draft`
- A skill file of exactly 64 KB was accepted although it should count as too large.  
  `packages/desktop/src/daemon/companion_skills.zig`
  - `companion skills: bad files stay listed and never come back truncated`
- The private temp folder for Codex chats was never created, because its permissions couldn't be set.  
  `packages/desktop/src/providers/codex.zig`
  - `a Codex chat's temp folder stays the same from its first message on`
- A dated Cursor version with a suffix was judged older than the same date without one.  
  `packages/desktop/src/providers/cursor.zig`
  - `cursor supervised turns need a recent enough build`
- A wrong database lookup broke the check that stops a follow-up being sent twice after a crash.  
  `packages/desktop/src/terminal/sessionizer.zig`
  - `companion decisions local continuation crash recovery: claim-before-delivery gap, retry after deferral, and post-commit crash dedupe`
- Chat mentions with square brackets in the title showed raw link code instead of a clean link.  
  `packages/desktop/src/ui/chat_markdown.zig`
  - `markdown mention tokens absorb leading @ and render clean clickable @Title links`
- The inbox still appeared in the main area while it was also shown in the right panel.  
  `packages/desktop/src/ui/companion.zig`
  - `full view puts needs-you, crew, and routines in a right panel inside the window across sizes and scales`
- The number badge on a tab ignored how many cards were waiting.  
  `packages/desktop/src/ui/companion.zig`
  - `full view needs-you cards carry their actions and activity and memory render`
- In the light theme, buttons looked the same with and without the mouse over them.  
  `packages/desktop/src/ui/theme.zig`
  - `shared ui design tokens enforce crisp whole-pixel strokes and readable states across themes`
- The workspace switcher button miscalculated its width, so names were cut off although they fit.  
  `packages/desktop/src/ui/workspace_strip.zig`
  - `top-bar workspace switcher pill shows All workspaces when open sidebar is in all-workspaces scope`
- Opening a notification while the app was closed crashed it, because navigation wasn't ready.  
  `packages/mobile_android/app/src/test/java/dev/verdeai/app/NotificationDeliveryTest.kt`
  - `coldStartCompanionsOwnTurnOpensItsChat`
  - `coldStartCrewChildCompletionOpensTheCompanionNotTheChild`
  - `coldStartOrdinaryPushOpensItsThread`

## Fails without the fix for a bug that really happened

- Streamed replies reached the phone in jumps of about 200 ms instead of flowing smoothly.  
  `packages/client_core/src/chat_test.zig`
  - `live reply streams smoothly: short reply over a 40 ms round trip`
- A watched companion chat re-sent all its shared data with every small piece of a streamed reply.  
  `packages/client_core/src/chat_test.zig`
  - `a watched companion thread streams without re-sending the shared projections every page`
- Tapping Retry on a failed download crashed the app while the computer was unreachable.  
  `packages/client_core/src/downloads_test.zig`
  - `Retry waits for the host when the slices are gone but their pass is still valid`
- When the system ran out of file handles, Verde thought its running Codex had ended and stopped it.  
  `packages/desktop/src/providers/codex.zig`
  - `a moment without free file handles does not end the running Codex`
- When the system ran out of file handles, Verde thought its running Codex had ended and stopped it.  
  `packages/desktop/src/providers/codex_peer.zig`
  - `a process that cannot be asked about has not ended, and is not recognised`
- Phone and web chats ran a remembered model instead of the default model shown on screen.  
  `packages/desktop/src/terminal/sessionizer.zig`
  - `a phone or web chat runs the default it showed, not a remembered model`
- An old working or blocked status stayed on a terminal after the next command.  
  `packages/desktop/src/terminal/sessionizer.zig`
  - `program status keeps a shell's own blocked report until its next command`
- An old working or blocked status stayed on a terminal after its shell had exited.  
  `packages/desktop/src/terminal/sessionizer.zig`
  - `program status clears live surfaces when the session's shell exits`
- An old working or blocked status stayed on a terminal after its session was killed.  
  `packages/desktop/src/terminal/sessionizer.zig`
  - `session.kill clears a live program status surface, even when cleaned up at once`
- An outdated save from another device brought back a chat message that had been rewound.  
  `packages/desktop/src/terminal/sessionizer.zig`
  - `rewind end to end: another client's stale state save cannot bring the rewound turn back, and undo still works`
- Choosing Default effort left the companion's current chat on the old effort level.  
  `packages/desktop/src/terminal/sessionizer.zig`
  - `companion effort: a picked Default clears a chat's Cursor or OpenCode variant, other syncs keep it`
- On Android, choosing Default effort in a companion's settings was ignored and not saved.  
  `packages/mobile_android/app/src/test/java/dev/verdeai/app/CompanionBrainSaveTest.kt`
  - `aDefaultEffortPickedInTheBrainSheetIsSaved`
- On Android, choosing Default effort when handing over a chat was ignored and not saved.  
  `packages/mobile_android/app/src/test/java/dev/verdeai/app/CompanionBrainSaveTest.kt`
  - `aHandOffTakesAPickedDefaultEffort`
- Tool cards started opened up, or the ones you opened weren't remembered for each chat.  
  `packages/mobile_android/app/src/test/java/dev/verdeai/app/OpenedCardsTest.kt`
  - `everyChatOpensCollapsedFailuresIncluded`
  - `anOpenedCardSurvivesAReturnAndTouchesNothingElse`
  - `anOpenedGroupStaysOpenWhenOlderHistoryExtendsIt`
  - `theCompanionsCompactRowsFollowTheSameRules`
- Voice messages or calls on Android could be sent twice, lost on leaving, or not saved.  
  `packages/mobile_android/app/src/test/java/dev/verdeai/app/VoiceTranscriptTest.kt`
  - `aSecondMessageWaitsForTheFirstAndNeitherIsSentTwice`
  - `talkingWhileATypedMessageIsGoingOutDoesNotSendItAgain`
  - `sendTappedWhileListeningSendsOnce`
  - `leavingRightAfterReleasingStillSends`
  - `leavingWhileListeningKeepsTheWordsAsADraft`
  - `aCallIsSavedOnceItsCompanionHasAConversation`
  - `aRefusedSaveIsTriedAgainAndEndsWithOneCopy`
  - `aWaitingCallGoesToTheCompanionItWasWith`
- The Verde server crashed at the end of its work because it released memory with the wrong size.  
  `packages/server/src/main.zig`
  - `resolved paths are freed at the length they were reserved with`
