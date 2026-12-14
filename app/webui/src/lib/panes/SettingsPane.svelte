<script>
  import {
    ui,
    send,
    formatDuration,
  } from '../bridge.svelte.js';
  import Keycap from '../Keycap.svelte';
  import TriggerPicker from '../TriggerPicker.svelte';
  import Toggle from '../Toggle.svelte';
  import { ToggleGroup } from 'bits-ui';
  import {
    FolderOpen,
    Mic,
    History,
    Rocket,
    Lock,
    AudioLines,
    SunMoon,
    Sparkles,
    Check,
  } from 'lucide-svelte';

  function fmtBytes(b) {
    if (!b) return '0 mb';
    const gb = b / 1024 ** 3;
    return gb >= 1 ? `${gb.toFixed(1)} gb` : `${Math.round(b / 1024 ** 2)} mb`;
  }


  // cleanupMode lives in ui.settings (synced by bridge pushes); the select
  // binds straight to it and onchange sends the change to Swift.
  function onCleanupModeChange(e) {
    send({ type: 'setSetting', key: 'cleanupMode', value: e.currentTarget.value });
  }

  const hours = $derived.by(() => {
    const buckets = Array(24).fill(0);
    for (const h of ui.history) buckets[new Date(h.date).getHours()]++;
    return buckets;
  });
  const peakHour = $derived(hours.indexOf(Math.max(...hours)));
</script>

<div class="wrap">
  <header class="head">
    <div>
      <h2>Settings</h2>
      <p>
        a few switches, no account, no cloud. <span class="hand hint-hand"
          >set it and forget it</span
        >
      </p>
    </div>
  </header>

  <!-- dictation -->
  <section class="card">
    <h3>
      <span
        class="ico"
        style="background:var(--pink); color:var(--hotpink)"
        ><Mic size={15} /></span
      > dictation
    </h3>
    <div class="keyblock">
      <Keycap />
    </div>
    <div class="row">
      <div class="rowtxt">
        <strong>trigger style</strong>
        <span>how your key behaves when you press it</span>
      </div>
      <TriggerPicker />
    </div>
    <div class="row">
      <div class="rowtxt">
        <SunMoon size={14} />
        <strong>appearance</strong>
        <span>follows your mac by default</span>
      </div>
      <ToggleGroup.Root
        type="single"
        value={ui.settings.appearance}
        onValueChange={(v) => {
          if (v) send({ type: 'setSetting', key: 'appearance', value: v });
        }}
        class="ap-seg"
        aria-label="appearance"
      >
        {#each [['light', 'light'], ['dark', 'dark']] as [value, label]}
          <!-- no explicit system option, until you pick, follows your Mac -->
          <ToggleGroup.Item
            value={value}
            class="ap-segitem {ui.settings.appearance === value ? 'on' : ''}"
            aria-label={label}
          >
            {label}
          </ToggleGroup.Item>
        {/each}
      </ToggleGroup.Root>
    </div>
    <div class="row">
      <div class="rowtxt">
        <History size={14} />
        <strong>save history</strong>
        <span>keep past dictations in the history pane</span>
      </div>
      <Toggle setting="historyEnabled" />
    </div>
    <div class="row">
      <div class="rowtxt">
        <Sparkles size={14} />
        <strong>clean up dictation</strong>
        <span>
          choose how typie cleans up your dictation before pasting.
        </span>
      </div>
      <div class="row" style="margin-top: 8px;">
        <select
          class="cleanup-select"
          bind:value={ui.settings.cleanupMode}
          onchange={onCleanupModeChange}
        >
          <option value="none">None — paste exactly what I said</option>
          <option value="apple">Apple Intelligence (built-in, macOS 26+)</option>
          <option value="local">Custom model (local T5, ~242 MB download)</option>
        </select>
      </div>
      <div class="ai-note" style="margin-top: 8px;">
        {#if ui.settings.cleanupMode === 'apple'}
          {#if ui.aiSettingSupported}
            Uses macOS 26+ on-device Apple Intelligence. Filler removal, grammar,
            punctuation, paragraph breaks. Nothing leaves this Mac.
          {:else}
            This Mac doesn't offer Apple Intelligence (needs macOS 26+ with
            Apple Intelligence enabled in System Settings). Falls back to raw text.
          {/if}
        {:else if ui.settings.cleanupMode === 'local'}
          {#if ui.cleanupModel?.status === 'downloading'}
            <Sparkles size={12} /> Downloading… {Math.round((ui.cleanupModel.fraction ?? 0) * 100)}%
            ({Math.round((ui.cleanupModel.fraction ?? 0) * 242)} / ~242 MB)
          {:else if ui.cleanupModel?.status === 'loading'}
            <Sparkles size={14} /> Starting local model…
          {:else if ui.cleanupModel?.status === 'ready'}
            <Check size={12} /> Custom model ready — dictation cleaned locally.
          {:else if ui.cleanupModel?.status === 'failed'}
            <span style="color: var(--pink)">{ui.cleanupModel?.error || 'Failed to start local model'}</span>
          {:else}
            <span>Not downloaded yet. Enable to download ~242 MB (one-time).</span>
          {/if}
        {:else}
          No cleanup — your words are pasted exactly as spoken.
        {/if}
      </div>
    </div>
    <div class="row">
      <div class="rowtxt">
        <Rocket size={14} />
        <strong>launch at login</strong>
        <span>typie waits in the menu bar from boot</span>
      </div>
      <Toggle setting="launchAtLogin" />
    </div>
  </section>

  <!-- audio -->
  <section class="card">
    <h3>
      <span
        class="ico"
        style="background:var(--lavender); color:var(--violet-ink)"
        ><AudioLines size={15} /></span
      > audio
    </h3>
    <div class="row">
      <div class="rowtxt">
        <strong>keep voice note audio</strong>
        <span>store the raw wav alongside each note (uses more disk)</span>
      </div>
      <Toggle setting="notesKeepAudio" />
    </div>
    <div class="row">
      <div class="rowtxt">
        <strong>mix mic into meetings</strong>
        <span>record your voice too, not just the call</span>
      </div>
      <Toggle setting="meetingMixMic" />
    </div>
    <div class="row">
      <div class="rowtxt">
        <strong>save transcript audio</strong>
        <span>keep recordings so you can scrub transcripts word-by-word</span>
      </div>
      <Toggle setting="transcriptsKeepAudio" />
    </div>
  </section>

  <!-- apple intelligence -->
  <section class="card">
    <h3>
      <span
        class="ico"
        style="background:var(--card-lavender, var(--card-grey)); color:#6d28d9"
        ><Sparkles size={15} /></span
      > apple intelligence
    </h3>
    <div class="row">
      <div class="rowtxt">
        <strong>ai summaries & fix</strong>
        <span>
          on-device Apple Intelligence adds AI titles, summaries, breakdowns
          and fix-with-AI to your transcripts. pretty slow, but pretty smart —
          and nothing ever leaves your Mac.
        </span>
        <span class="ai-note">
          {#if ui.aiSettingSupported}
            needs macOS 26 or newer, with Apple Intelligence enabled in
            System Settings. if it's off there, the toggle has no effect.
          {:else}
            this Mac doesn't offer Apple Intelligence right now — it needs
            macOS 26 or newer with Apple Intelligence enabled in System
            Settings — so this toggle has no effect.
          {/if}
        </span>
      </div>
      <Toggle setting="aiEnabled" />
    </div>
  </section>

  <!-- storage -->
  <section class="card">
    <h3>
      <span
        class="ico"
        style="background:var(--card-mint); color:var(--green-deep)"
        ><FolderOpen size={15} /></span
      > storage
    </h3>
    <div class="row">
      <div class="rowtxt">
        <strong>{fmtBytes(ui.storage.usedBytes)} used</strong>
        <span>notes, transcripts and models, all under typie's folder</span>
      </div>
      <button
        class="btn btn-ghost small"
        onclick={() => send({ type: 'revealStorage' })}
      >
        <FolderOpen size={13} /> reveal in finder
      </button>
    </div>
  </section>

  <footer>
    <p class="small">typie v0.3.0 · open source · MIT</p>
  </footer>
</div>

<style>
  .wrap {
    padding: 16px;
    display: flex;
    flex-direction: column;
    gap: 16px;
  }

  .card {
    background: var(--card);
    border-radius: 12px;
    padding: 16px;
  }

  .card h3 {
    margin: 0 0 12px;
    font-size: 14px;
    font-weight: 600;
    display: flex;
    align-items: center;
    gap: 8px;
  }

  .ico {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 28px;
    height: 28px;
    border-radius: 8px;
  }

  .row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
  }

  .rowtxt {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .rowtxt strong {
    font-size: 13px;
    font-weight: 500;
  }

  .rowtxt span {
    font-size: 12px;
    color: var(--text-dim);
  }

  .keyblock {
    margin-top: 8px;
  }

  .ai-note {
    font-size: 11px;
    color: var(--text-dim);
    line-height: 1.5;
  }

  .ai-note .error {
    color: var(--pink);
  }

  .cleanup-select {
    width: 100%;
    padding: 8px 12px;
    border-radius: 8px;
    border: 1px solid var(--border);
    background: var(--card);
    color: var(--text);
    font-size: 13px;
    font-family: inherit;
    cursor: pointer;
  }

  .cleanup-select:focus {
    outline: none;
    border-color: var(--pink);
    box-shadow: 0 0 0 2px var(--pink-alpha);
  }

  .progress {
    height: 4px;
    background: var(--border);
    border-radius: 2px;
    overflow: hidden;
  }

  .progress > div {
    height: 100%;
    background: var(--pink);
    transition: width 0.2s;
  }

  .stat {
    font-size: 12px;
    color: var(--text-dim);
  }

  .stat.done {
    color: var(--green);
  }

  .btn-ghost {
    background: transparent;
    border: 1px solid var(--border);
    color: var(--text);
    padding: 6px 12px;
    border-radius: 8px;
    font-size: 12px;
    cursor: pointer;
  }

  .btn-ghost:hover {
    background: var(--hover);
  }

  .small {
    font-size: 12px;
    padding: 4px 8px;
  }

  .small {
    padding: 4px 8px;
    font-size: 12px;
  }

  .wrap {
    display: flex;
    flex-direction: column;
    gap: 16px;
  }

  .head {
    margin-bottom: 8px;
  }

  .head h2 {
    margin: 0 0 4px;
    font-size: 16px;
  }

  .head p {
    margin: 0;
    font-size: 12px;
    color: var(--text-dim);
  }

  .trio {
    display: flex;
    gap: 12px;
  }

  .trio-card {
    flex: 1;
    background: var(--card);
    border-radius: 12px;
    padding: 16px;
    text-align: center;
  }

  .tile {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 40px;
    height: 40px;
    border-radius: 10px;
    margin-bottom: 8px;
  }

  .trio-card strong {
    display: block;
    margin-bottom: 4px;
    font-size: 13px;
  }

  .trio-card span {
    font-size: 11px;
    color: var(--text-dim);
  }

  .welcome {
    text-align: center;
  }

  .welcome h1 {
    margin: 0 0 8px;
    font-size: 22px;
  }

  .welcome .sub {
    margin: 0 0 24px;
    color: var(--text-dim);
  }

  .trio {
    display: flex;
    gap: 12px;
    margin-top: 16px;
  }

  .trio-card {
    flex: 1;
    background: var(--card);
    border-radius: 12px;
    padding: 16px;
    text-align: center;
  }

  .tile {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 40px;
    height: 40px;
    border-radius: 10px;
    margin-bottom: 8px;
  }

  .trio-card strong {
    display: block;
    margin-bottom: 4px;
    font-size: 13px;
  }

  .trio-card span {
    font-size: 11px;
    color: var(--text-dim);
  }

  .card.feat {
    display: flex;
    align-items: center;
    gap: 12px;
    padding: 12px;
  }

  .tile.sm {
    width: 32px;
    height: 32px;
    border-radius: 8px;
  }

  .feat-row {
    display: flex;
    gap: 12px;
  }

  .card.feat {
    flex: 1;
    background: var(--card);
    border-radius: 12px;
    padding: 12px;
    display: flex;
    align-items: flex-start;
    gap: 10px;
  }

  .btn {
    padding: 10px 16px;
    border-radius: 8px;
    font-weight: 500;
    cursor: pointer;
    border: none;
  }

  .btn-pink {
    background: var(--pink);
    color: white;
  }

  .btn-ghost {
    background: transparent;
    border: 1px solid var(--border);
    color: var(--text);
  }

  .small {
    padding: 6px 10px;
    font-size: 11px;
  }

  .keyblock {
    margin-top: 8px;
  }

  .perm-list {
    display: flex;
    flex-direction: column;
    gap: 12px;
  }

  .perm-list > div {
    display: flex;
    align-items: flex-start;
    gap: 12px;
  }

  .perm-list .tile {
    width: 32px;
    height: 32px;
    border-radius: 8px;
    flex-shrink: 0;
  }

  .perm-list .body {
    flex: 1;
  }

  .perm-list strong {
    display: block;
    font-size: 13px;
    margin-bottom: 2px;
  }

  .perm-list p {
    margin: 0;
    font-size: 11px;
    color: var(--text-dim);
  }

  .perms .perm-list {
    margin-top: 8px;
  }

  .perms .perm-list > div {
    margin-bottom: 8px;
  }

  .card .body {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  .card .body .stat {
    font-size: 11px;
    color: var(--text-dim);
  }

  .card .body .stat.done {
    color: var(--green);
  }

  .card dlrow {
    display: flex;
    flex-direction: column;
    gap: 8px;
  }

  .card .dlrow > div {
    padding: 8px 0;
    border-bottom: 1px solid var(--border);
  }

  .card .dlrow > div:last-child {
    border-bottom: none;
  }

  .card dlrow header.rowhead {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 4px;
  }

  .card .dlrow header.rowhead strong {
    font-size: 13px;
    font-weight: 500;
  }

  .rowhead .mono-kicker {
    font-size: 11px;
    color: var(--text-dim);
  }

  .card .body .error {
    color: var(--pink);
    font-size: 11px;
  }

  .progress {
    height: 4px;
    background: var(--border);
    border-radius: 2px;
    overflow: hidden;
  }

  .progress > div {
    height: 100%;
    background: var(--pink);
    transition: width 0.2s;
  }

  .dlrow .body {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .dlrow .body p {
    margin: 0;
    font-size: 12px;
  }

  .dlrow .body span {
    font-size: 10px;
    color: var(--text-dim);
  }

  .dlrow header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 8px;
  }

  .dlrow header strong {
    font-size: 13px;
    font-weight: 500;
  }

  .dlrow .mono-kicker {
    font-size: 11px;
    color: var(--text-dim);
  }

  .card .dlrow > div:last-child {
    border-bottom: none;
  }

  .row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
  }

  .row > div {
    flex: 1;
  }

  .ai-note {
    font-size: 11px;
    color: var(--text-dim);
    line-height: 1.5;
  }

  .ai-note .error {
    color: var(--pink);
  }

  .cleanup-select {
    width: 100%;
    padding: 8px 12px;
    border-radius: 8px;
    border: 1px solid var(--border);
    background: var(--card);
    color: var(--text);
    font-size: 13px;
    font-family: inherit;
    cursor: pointer;
  }

  .cleanup-select:focus {
    outline: none;
    border-color: var(--pink);
    box-shadow: 0 0 0 2px var(--pink-alpha);
  }

  .progress {
    height: 4px;
    background: var(--border);
    border-radius: 2px;
    overflow: hidden;
  }

  .progress > div {
    height: 100%;
    background: var(--pink);
    transition: width 0.2s;
  }

  .row > .cleanup-select {
    max-width: 320px;
  }

  .row > .ai-note {
    flex: 1;
  }

  .row > input[type="hidden"] {
    display: none;
  }

  .cleanup-select {
    appearance: none;
    background-image: url("data:image/svg+xml,%3csvg xmlns='http://www.w3.org/2000/svg' fill='none' viewBox='0 0 20 20'%3e%3cpath stroke='%236b7280' stroke-linecap='round' stroke-linejoin='round' stroke-width='1.5' d='M6 8l4 4 4-4'/%3e%3c/svg%3e");
    background-position: right 8px center;
    background-repeat: no-repeat;
    background-size: 16px;
    padding-right: 32px;
  }
</style>