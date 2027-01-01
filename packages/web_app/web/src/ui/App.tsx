import { ChatSearchButton, MAIN_CHAT_FIND, DRAWER_CHAT_FIND, handleChatFindKey, mountedChatFind, paneFindKey } from './ChatFindBar'
import { chatFindKey } from '../lib/keybinds'
import { Show, createEffect, createSignal, on, onCleanup, onMount } from 'solid-js'

import { store } from '../lib/store'
import { applyReducedMotion } from '../lib/ui_config'
import { isSubagentThreadId } from '../lib/types'
import { FileViewer, fileViewerOpen } from './FileViewer'
import { History, historyOpen } from './History'
import { IssuePicker } from './IssuePicker'
import { IssueBadges } from './IssueChips'
import { Icon } from './Icons'
import { Palette, Settings, WorkspaceDialog } from './Overlays'
import { ActionDialog } from './ActionDialog'
import { CompanionDock, CompanionHost } from './Companion'
import { CompanionsHere } from './CompanionChatBits'
import { CompanionMainArea } from './CompanionMain'
import { companion } from '../lib/companion_state'
import { NeedsYouButton, NeedsYouCue } from './NeedsYou'
import { InsightsView } from './Insights'
import { insights, shouldPassTabThroughForInsights } from '../lib/insights'
import { PrefixBar } from './PrefixBar'
import { PaneActionsButton, Sidebar } from './Sidebar'
import { WorkspaceCanvas } from './WorkspaceCanvas'
import { DesktopViewer, desktopViewerOpen } from './DesktopViewer'
import { GitChangesLayer } from './CommitSheet'
import { GitChangesChip } from './GitChanges'
import { SidePanelDock, SidePanelSheet, SidePanelSheetButton } from './SidePanel'
import { WorkspaceFileViewer, workspaceFileViewerOpen } from './WorkspaceFiles'

export function App() {
  onMount(() => {
    store.start()
    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || desktopViewerOpen()) return
      if (shouldPassTabThroughForInsights(event, insights.isOpen(), Boolean(store.prefixMode()))) return
      if (chatFindKey(event)) {
        const target = event.target instanceof Element ? event.target : null
        const overlay = store.drawerOpen() || store.paletteOpen() || store.prefixMode() ||
          document.querySelector('[aria-modal="true"]:not([data-companion-drawer]), dialog[open]') ||
          target?.closest('[role="menu"], [role="dialog"]:not([data-companion-drawer]), [data-terminal-pane]')
        if (!overlay && !insights.isOpen()) {
          const pane = store.focusedPane()
          const key = companion.panelOpen() ? DRAWER_CHAT_FIND :
            companion.mainView() === 'companion' ? MAIN_CHAT_FIND :
            !companion.mainView() && pane?.kind === 'chat' ? paneFindKey(pane) : ''
          if (handleChatFindKey(event, mountedChatFind(key))) return
        }
      }
      store.handleKey(event)
    }
    window.addEventListener('keydown', onKey)
    onCleanup(() => window.removeEventListener('keydown', onKey))
  })

  // verde.json is the source of truth for motion, per area like the desktop.
  createEffect(() => applyReducedMotion(store.uiConfig().reduced_motion_parts))

  // Keep the drawer mounted for its slide-out so closing animates too.
  const DRAWER_EXIT_MS = 200
  const [drawerMounted, setDrawerMounted] = createSignal(false)
  let drawerExitTimer: ReturnType<typeof setTimeout> | undefined
  createEffect(() => {
    clearTimeout(drawerExitTimer)
    if (store.drawerOpen()) setDrawerMounted(true)
    else drawerExitTimer = setTimeout(() => setDrawerMounted(false), DRAWER_EXIT_MS)
  })
  onCleanup(() => clearTimeout(drawerExitTimer))

  const focused = () => store.focusedPane()
  // Picking a workspace or pane leaves full-canvas views (companion or insights).
  createEffect(on(() => [store.workspaceId(), store.focusedPaneId()], () => {
    if (companion.mainView()) companion.closeMain()
    if (insights.isOpen()) insights.close()
  }, { defer: true }))
  // Keep full-canvas companion and insights views mutually exclusive.
  createEffect(on(() => companion.mainView(), (view) => {
    if (view && insights.isOpen()) insights.close()
  }, { defer: true }))
  createEffect(on(() => insights.isOpen(), (open) => {
    if (open) {
      store.setDrawerOpen(false)
      if (companion.mainView()) companion.closeMain()
    }
  }, { defer: true }))

  return (
    <div class="flex h-full min-h-0 bg-[var(--chat-black)]">
      {/* The docked sidebar is either fully shown or fully hidden (no icon
          rail); the inner box keeps its width so the slide does not reflow. */}
      <div
        class="sidebar-rail hidden shrink-0 lg:block"
        style={{ width: store.sidebarHidden() ? '0px' : 'var(--sidebar-w)' }}
        aria-hidden={store.sidebarHidden()}
        inert={store.sidebarHidden()}
      >
        <div class="h-full w-[var(--sidebar-w)]">
          <Sidebar />
        </div>
      </div>

      <Show when={drawerMounted()}>
        {/* absolute, not fixed: iOS standalone clips fixed boxes to its short
            layout viewport (see styles.css), and #app already fills the screen. */}
        <div class={`absolute inset-0 z-30 lg:hidden ${store.drawerOpen() ? 'drawer-open' : 'drawer-closing'}`}>
          <button
            type="button"
            class="drawer-backdrop absolute inset-0 bg-black/50"
            aria-label="Close workspace drawer"
            onClick={() => store.setDrawerOpen(false)}
          />
          <div class="drawer-panel absolute inset-y-0 left-0 w-[min(380px,92vw)] bg-[var(--panel)] pt-[var(--safe-top)] shadow-[8px_0_40px_rgba(0,0,0,0.45)]">
            <Sidebar drawer />
          </div>
        </div>
      </Show>

      <div class="relative flex min-w-0 flex-1 flex-col overflow-hidden">
        <div class="flex h-[calc(2.75rem+var(--safe-top))] shrink-0 items-center gap-2 border-b border-[var(--border-muted)] bg-[var(--panel)] px-2 pt-[var(--safe-top)] lg:hidden">
          <button
            type="button"
            class="grid h-10 w-10 place-items-center text-[var(--text-subtle)]"
            onClick={() => store.setDrawerOpen(true)}
            aria-label="Open workspaces"
          >
            <Icon name="menu" />
          </button>
          <div class="min-w-0 flex-1 truncate text-[14px] font-medium">
            {insights.isOpen()
              ? 'Machines & Usage'
              : companion.mainView() === 'needs'
                ? 'Needs you'
                : companion.mainView()
                  ? (companion.active()?.name ?? 'Companions')
                  : focused()
                    ? store.paneTitle(focused()!)
                    : (store.workspace()?.label ?? 'Verde')}
          </div>
          <Show when={!insights.isOpen() && focused()?.kind === 'chat' ? focused() : undefined} keyed>
            {(pane) => <><IssueBadges pane={pane} /><GitChangesChip pane={pane} /></>}
          </Show>
          <Show when={!insights.isOpen() && !companion.mainView() && focused()?.kind === 'chat' && focused()?.thread_id}>
            <ChatSearchButton onClick={button => {
              const pane = focused()
              if (pane) mountedChatFind(paneFindKey(pane))?.show(button)
            }} />
          </Show>
          <Show when={!insights.isOpen()}>
            <SidePanelSheetButton />
          </Show>
          <NeedsYouButton variant="icon" />
          <CompanionDock variant="icon" />
          <Show
            when={!insights.isOpen() && (focused()?.kind === 'chat' || focused()?.kind === 'terminal') ? focused() : undefined}
            keyed
          >
            {(pane) => <PaneActionsButton pane={pane} mobile />}
          </Show>
        </div>

        <Show
          when={!insights.isOpen()}
          fallback={<InsightsView />}
        >
          <Show
            when={!companion.mainView()}
            fallback={<CompanionMainArea />}
          >
            <CompanionsHere workspace_id={store.workspace()?.workspace_id} />
            <WorkspaceCanvas />
          </Show>
        </Show>
        <PrefixBar />
        <Show when={store.sidebarHidden()}>
          <div class="absolute bottom-3 left-3 z-20 hidden items-center gap-1.5 lg:flex">
            <button
              type="button"
              class="grid h-8 w-8 place-items-center rounded-[7px] border border-[var(--border-muted)] bg-[var(--panel)] text-[var(--text-subtle)] shadow-[0_6px_20px_rgba(0,0,0,0.35)] hover:text-white"
              aria-label="Show sidebar"
              title="Show sidebar (Ctrl+S)"
              onClick={() => store.setSidebarHidden(false)}
            >
              <Icon name="expand" class="h-4 w-4" />
            </button>
            <button
              type="button"
              class={`grid h-8 w-8 place-items-center rounded-[7px] border border-[var(--border-muted)] bg-[var(--panel)] shadow-[0_6px_20px_rgba(0,0,0,0.35)] hover:text-white ${
                insights.isOpen() ? 'text-[var(--accent)]' : 'text-[var(--text-subtle)]'
              }`}
              aria-label="Machines and Usage"
              title="Machines & Usage"
              onClick={() => (insights.isOpen() ? insights.close() : insights.open('machines'))}
            >
              <Icon name="gauge" class="h-4 w-4" />
            </button>
          </div>
          <NeedsYouButton variant="floating" />
          <CompanionDock variant="floating" />
        </Show>
        <SidePanelSheet />
      </div>

      <SidePanelDock />

      <Palette />
      <Settings />
      <WorkspaceDialog />
      <ActionDialog />
      <History />
      <IssuePicker />
      <FileViewer />
      <WorkspaceFileViewer />
      <DesktopViewer />
      <GitChangesLayer />
      <CompanionHost />
      <NeedsYouCue />
      <NoticeToast />
    </div>
  )
}

const NOTICE_TOAST_MS = 4000

/// Global home for store.notice. The focused chat composer renders the notice
/// inline, so the toast only covers what that misses: a terminal or empty
/// workspace in focus, a sub-agent pane, or an overlay covering the composer.
function NoticeToast() {
  const overlayOpen = () =>
    store.paletteOpen() || store.settingsOpen() || store.workspaceDialogOpen() || historyOpen() || fileViewerOpen() || workspaceFileViewerOpen() ||
    store.issues.pickerWorkspace() !== null
  const composerShows = () => {
    // The inbox has no composer, and says there why an answer did not go through.
    if (companion.mainView() === 'needs') return false
    const pane = store.focusedPane()
    return pane?.kind === 'chat' && !isSubagentThreadId(pane.thread_id)
  }
  const [dismissed, setDismissed] = createSignal<string | null>(null)
  const text = () => {
    const notice = store.notice()
    if (!notice || notice === dismissed()) return null
    return overlayOpen() || !composerShows() ? notice : null
  }
  createEffect(() => {
    const notice = store.notice()
    if (!notice) return setDismissed(null)
    // Hides only the toast: the composer keeps its own copy until the store
    // clears it.
    const timer = setTimeout(() => setDismissed(notice), NOTICE_TOAST_MS)
    onCleanup(() => clearTimeout(timer))
  })
  return (
    // absolute, not fixed: see the drawer note above. The live region stays
    // mounted so the text change is announced.
    <div
      role="status"
      aria-live="polite"
      class="pointer-events-none absolute inset-x-0 bottom-[calc(16px+var(--safe-bottom))] z-50 flex justify-center px-3"
    >
      <Show when={text()} keyed>
        {(notice) => (
          <button
            type="button"
            class="anim-reveal pointer-events-auto w-full max-w-[28rem] rounded-[10px] border border-[color-mix(in_srgb,var(--warning)_55%,var(--border-muted))] bg-[var(--panel)] px-3.5 py-2.5 text-left text-[13px] text-[var(--text)] shadow-lg"
            aria-label={`${notice} (dismiss)`}
            onClick={() => setDismissed(notice)}
          >
            {notice}
          </button>
        )}
      </Show>
    </div>
  )
}
