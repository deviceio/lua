// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/website"
import topbar from "../vendor/topbar"

import {EditorView, keymap, lineNumbers, highlightActiveLine, drawSelection, dropCursor, rectangularSelection, crosshairCursor, highlightSpecialChars} from "@codemirror/view"
import {EditorState, Compartment} from "@codemirror/state"
import {defaultKeymap, history, historyKeymap, indentWithTab} from "@codemirror/commands"
import {StreamLanguage, syntaxHighlighting, defaultHighlightStyle, indentOnInput, bracketMatching, foldKeymap} from "@codemirror/language"
import {closeBrackets, closeBracketsKeymap} from "@codemirror/autocomplete"
import {highlightSelectionMatches, searchKeymap} from "@codemirror/search"
import {lua} from "@codemirror/legacy-modes/mode/lua"
import {oneDark} from "@codemirror/theme-one-dark"
import tippy, {delegate} from "tippy.js"
import "tippy.js/dist/tippy.css"
import "tippy.js/animations/shift-away.css"

const themeCompartment = new Compartment()

const editorTheme = EditorView.theme({
  "&": {
    height: "100%",
    fontSize: "13px",
    backgroundColor: "transparent",
  },
  "&.cm-focused": {
    outline: "none",
  },
  ".cm-content": {
    fontFamily: "ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace",
    padding: "12px 0",
    caretColor: "var(--color-primary, #6366f1)",
  },
  ".cm-scroller": {
    fontFamily: "inherit",
    overflow: "auto",
    lineHeight: "1.55",
  },
  ".cm-gutters": {
    backgroundColor: "transparent",
    border: "none",
    color: "color-mix(in oklch, currentColor 35%, transparent)",
  },
  ".cm-activeLineGutter, .cm-activeLine": {
    backgroundColor: "color-mix(in oklch, currentColor 6%, transparent)",
  },
  ".cm-lineNumbers .cm-gutterElement": {
    padding: "0 12px 0 8px",
    minWidth: "2.5em",
  },
})

function darkActive() {
  const t = document.documentElement.dataset.theme
  if (t === "dark") return true
  if (t === "light") return false
  return window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches
}

function themeExt() {
  return darkActive() ? oneDark : []
}

const LuaEditor = {
  mounted() {
    const textarea = this.el.querySelector("textarea")
    if (!textarea) return

    this.textarea = textarea
    // Hide the underlying textarea but keep it in the form.
    textarea.style.display = "none"
    textarea.setAttribute("tabindex", "-1")
    textarea.setAttribute("aria-hidden", "true")

    this.storageBase = this.el.dataset.storageKey || null
    this.exampleId = this.el.dataset.exampleId || null
    const computeStorageKey = () =>
      this.storageBase && this.exampleId ? `${this.storageBase}:${this.exampleId}` : null
    this.storageKey = computeStorageKey()

    const readSaved = (key) => {
      try {
        return key ? window.localStorage.getItem(key) : null
      } catch (e) {
        return null
      }
    }

    const restoreFromStorage = (() => {
      if (!this.storageKey) return null
      const url = new URL(window.location.href)
      if (url.searchParams.has("source")) return null
      const saved = readSaved(this.storageKey)
      if (!saved || saved === textarea.value) return null
      return saved
    })()

    const submitForm = () => {
      const form = this.el.closest("form")
      if (form) form.requestSubmit()
      return true
    }

    const syncToTextarea = () => {
      const val = this.view.state.doc.toString()
      // The server keeps 20,000 bytes of a script. One character past that is
      // enough for it to say a script is too long, whatever its length, and
      // keeps each message within the socket's limit.
      const sent = val.slice(0, 20001)
      if (this.textarea.value !== sent) {
        this.textarea.value = sent
        // Trigger phx-change on the form
        this.textarea.dispatchEvent(new Event("input", {bubbles: true}))
      }
      if (this.storageKey) {
        try {
          window.localStorage.setItem(this.storageKey, val)
        } catch (e) {
          /* quota or private mode — ignore */
        }
      }
    }

    let lastLine = null
    const broadcastLine = (n) => {
      if (n == null) return
      if (n === lastLine) return
      lastLine = n
      document.dispatchEvent(
        new CustomEvent("lua-bytecode:highlight", {detail: {line: n}})
      )
    }

    const pushCursorLine = () => {
      const state = this.view.state
      const head = state.selection.main.head
      broadcastLine(state.doc.lineAt(head).number)
    }

    const pushHoverLine = (event) => {
      if (!this.view) return
      const pos = this.view.posAtCoords({x: event.clientX, y: event.clientY})
      if (pos == null) return
      broadcastLine(this.view.state.doc.lineAt(pos).number)
    }

    const clearHoverLine = () => {
      if (lastLine === null) return
      lastLine = null
      document.dispatchEvent(
        new CustomEvent("lua-bytecode:highlight", {detail: {line: null}})
      )
    }

    this.view = new EditorView({
      doc: textarea.value,
      parent: this.el,
      extensions: [
        lineNumbers(),
        highlightSpecialChars(),
        history(),
        drawSelection(),
        dropCursor(),
        EditorState.allowMultipleSelections.of(true),
        indentOnInput(),
        bracketMatching(),
        closeBrackets(),
        rectangularSelection(),
        crosshairCursor(),
        highlightActiveLine(),
        highlightSelectionMatches(),
        StreamLanguage.define(lua),
        syntaxHighlighting(defaultHighlightStyle, {fallback: true}),
        keymap.of([
          {key: "Mod-Enter", run: submitForm, preventDefault: true},
          ...closeBracketsKeymap,
          ...defaultKeymap,
          ...searchKeymap,
          ...historyKeymap,
          ...foldKeymap,
          indentWithTab,
        ]),
        EditorView.updateListener.of((update) => {
          if (update.docChanged) syncToTextarea()
          if (update.selectionSet && !update.docChanged) pushCursorLine()
        }),
        editorTheme,
        themeCompartment.of(themeExt()),
      ],
    })

    // Restore from localStorage if applicable, before sync.
    if (restoreFromStorage) {
      this.view.dispatch({
        changes: {from: 0, to: this.view.state.doc.length, insert: restoreFromStorage},
      })
    }

    // Sync initial value (in case textarea had different value)
    syncToTextarea()

    // Dispatch a DOM event on every editor-line change so the bytecode
    // panel can highlight the matching rows. Deduped by line; cleared
    // when the mouse leaves the editor.
    this.view.scrollDOM.addEventListener("mousemove", pushHoverLine)
    this.view.scrollDOM.addEventListener("mouseleave", clearHoverLine)
    this._hoverHandler = pushHoverLine
    this._hoverLeaveHandler = clearHoverLine

    // Listen for server-pushed source updates (e.g. when loading an example).
    //
    // `example_id` rebinds the storage key so each example's edits are saved
    // independently. `clear_storage` wipes any saved edits for that example,
    // used by the Reset button to drop back to the pristine source. When
    // switching examples (no clear_storage), prefer the user's saved edits
    // for that example over the pushed default.
    this.handleEvent("lua-editor:set-source", ({source, example_id, clear_storage, target}) => {
      if (target && target !== this.el.id) return
      if (example_id !== undefined) {
        this.exampleId = example_id || null
        this.storageKey = computeStorageKey()
      }
      if (clear_storage && this.storageKey) {
        try {
          window.localStorage.removeItem(this.storageKey)
        } catch (e) {
          /* ignore */
        }
      }
      let next = source
      if (!clear_storage && this.storageKey) {
        const saved = readSaved(this.storageKey)
        if (saved) next = saved
      }
      const current = this.view.state.doc.toString()
      if (current === next) return
      this.view.dispatch({
        changes: {from: 0, to: this.view.state.doc.length, insert: next},
      })
    })

    // Listen for client-side focus requests (e.g. clicking a bytecode row).
    // The BytecodeHighlight hook dispatches this directly on document; no
    // server round-trip.
    this._onFocusLine = (e) => {
      const lineNum = parseInt(e.detail?.line, 10)
      if (!Number.isFinite(lineNum)) return
      const doc = this.view.state.doc
      if (lineNum < 1 || lineNum > doc.lines) return
      const info = doc.line(lineNum)
      this.view.dispatch({
        selection: {anchor: info.from},
        effects: EditorView.scrollIntoView(info.from, {y: "center"}),
      })
      this.view.focus()
    }
    document.addEventListener("lua-editor:focus-line", this._onFocusLine)

    // Listen for theme changes on the <html> element so highlight updates live.
    this.themeObserver = new MutationObserver(() => {
      this.view.dispatch({effects: themeCompartment.reconfigure(themeExt())})
    })
    this.themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme"],
    })
  },

  destroyed() {
    if (this.themeObserver) this.themeObserver.disconnect()
    if (this.view) {
      if (this._hoverHandler) {
        this.view.scrollDOM.removeEventListener("mousemove", this._hoverHandler)
      }
      if (this._hoverLeaveHandler) {
        this.view.scrollDOM.removeEventListener("mouseleave", this._hoverLeaveHandler)
      }
    }
    if (this._onFocusLine) {
      document.removeEventListener("lua-editor:focus-line", this._onFocusLine)
    }
    if (this.view) this.view.destroy()
  },
}

// Cross-highlights every bytecode row that shares a `data-line` with the
// row currently under the mouse, and dispatches a focus-line event on
// click so the editor scrolls to that source line. Also listens for
// `lua-bytecode:highlight` events from the editor hook so editor
// scrubbing drives the same highlight.
//
// Listeners attach to `this.el` (the scroll container) rather than the
// inner tbody so they survive re-renders when the user clicks Run.
const BytecodeHighlight = {
  mounted() {
    const root = this.el
    let current = null
    const setLine = (line) => {
      const next = line == null || line === "" ? null : String(line)
      if (next === current) return
      if (current !== null) {
        root
          .querySelectorAll(`tr[data-line="${current}"]`)
          .forEach((tr) => tr.classList.remove("is-hovered"))
      }
      if (next !== null) {
        root
          .querySelectorAll(`tr[data-line="${next}"]`)
          .forEach((tr) => tr.classList.add("is-hovered"))
      }
      current = next
    }

    this._onOver = (e) => {
      const tr = e.target.closest("tr[data-line]")
      if (!tr || !root.contains(tr)) return
      setLine(tr.dataset.line)
    }
    this._onLeave = () => setLine(null)
    this._onClick = (e) => {
      if (e.target.closest("a")) return
      const tr = e.target.closest("tr[data-line]")
      if (!tr || !root.contains(tr)) return
      const n = parseInt(tr.dataset.line, 10)
      if (!Number.isFinite(n)) return
      document.dispatchEvent(
        new CustomEvent("lua-editor:focus-line", {detail: {line: n}})
      )
    }
    this._onExternalHighlight = (e) => setLine(e.detail?.line)

    root.addEventListener("mouseover", this._onOver)
    root.addEventListener("mouseleave", this._onLeave)
    root.addEventListener("click", this._onClick)
    document.addEventListener("lua-bytecode:highlight", this._onExternalHighlight)
  },
  destroyed() {
    if (this._onOver) this.el.removeEventListener("mouseover", this._onOver)
    if (this._onLeave) this.el.removeEventListener("mouseleave", this._onLeave)
    if (this._onClick) this.el.removeEventListener("click", this._onClick)
    if (this._onExternalHighlight) {
      document.removeEventListener(
        "lua-bytecode:highlight",
        this._onExternalHighlight
      )
    }
  },
}

// Manages a multi-snippet code block rendered by
// `DemoWeb.CoreComponents.code_block/1`. The component renders every
// snippet server-side, stacked in a single grid cell so the container
// reserves the tallest snippet's height. This code picks a random
// initial snippet and wires the dot buttons below the block for
// manual switching — no auto-advance, no page jumps.
//
// Lives outside the LiveView hooks because the marketing pages are
// controller-rendered, not LiveViews.
function startCodeRotator(el) {
  if (el.__codeRotator) return
  const snippets = Array.from(el.querySelectorAll("[data-snippet-index]"))
  if (snippets.length < 2) return

  const filename = document.querySelector(
    `[data-code-filename-for="${el.id}"]`
  )
  const dotsContainer = document.querySelector(
    `[data-code-dots-for="${el.id}"]`
  )
  const dots = dotsContainer
    ? Array.from(dotsContainer.querySelectorAll("[data-snippet-target]"))
    : []

  const show = (idx) => {
    snippets.forEach((node, i) => {
      const active = i === idx
      node.classList.toggle("invisible", !active)
      node.setAttribute("aria-hidden", active ? "false" : "true")
    })
    dots.forEach((dot, i) => {
      if (i === idx) {
        dot.setAttribute("data-active", "")
      } else {
        dot.removeAttribute("data-active")
      }
    })
    if (filename) {
      const label = snippets[idx].dataset.label
      if (label) filename.textContent = label
    }
  }

  const initial = Math.floor(Math.random() * snippets.length)
  show(initial)

  const onClick = (event) => {
    const target = event.target.closest("[data-snippet-target]")
    if (!target || !dotsContainer.contains(target)) return
    const idx = parseInt(target.dataset.snippetTarget, 10)
    if (Number.isFinite(idx)) show(idx)
  }

  if (dotsContainer) dotsContainer.addEventListener("click", onClick)

  el.__codeRotator = {
    stop() {
      if (dotsContainer) dotsContainer.removeEventListener("click", onClick)
      el.__codeRotator = null
    },
  }
}

function initCodeRotators(root = document) {
  root.querySelectorAll("pre.highlight[data-rotate]").forEach(startCodeRotator)
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", () => initCodeRotators())
} else {
  initCodeRotators()
}
window.addEventListener("phx:page-loading-stop", () => initCodeRotators())

// Compresses a string with gzip and returns a URL-safe base64 string
// without padding. Used for `?source=` shareable playground links.
async function gzipBase64Url(text) {
  if (typeof CompressionStream === "undefined") {
    // Fallback for older browsers: raw base64 (no compression).
    return btoa(unescape(encodeURIComponent(text)))
      .replace(/\+/g, "-")
      .replace(/\//g, "_")
      .replace(/=+$/, "")
  }
  const bytes = new TextEncoder().encode(text)
  const stream = new Blob([bytes]).stream().pipeThrough(new CompressionStream("gzip"))
  const gzipped = new Uint8Array(await new Response(stream).arrayBuffer())
  let bin = ""
  for (let i = 0; i < gzipped.length; i++) bin += String.fromCharCode(gzipped[i])
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
}

const ShareSnippet = {
  mounted() {
    this.el.addEventListener("click", async (e) => {
      e.preventDefault()
      const textarea = document.getElementById(this.el.dataset.shareSource || "lua-source")
      if (!textarea) return
      const label = this.el.querySelector("[data-share-label]")
      const original = label ? label.textContent : null
      try {
        const encoded = await gzipBase64Url(textarea.value || "")
        const url = new URL(window.location.href)
        url.pathname = this.el.dataset.sharePath || "/playground"
        url.search = "?source=" + encoded
        const shareUrl = url.toString()
        if (navigator.clipboard && window.isSecureContext) {
          await navigator.clipboard.writeText(shareUrl)
        } else {
          // Fallback: temporary textarea + execCommand
          const t = document.createElement("textarea")
          t.value = shareUrl
          t.style.position = "fixed"
          t.style.opacity = "0"
          document.body.appendChild(t)
          t.select()
          document.execCommand("copy")
          document.body.removeChild(t)
        }
        // Replace current URL silently so the share state survives reloads
        window.history.replaceState({}, "", shareUrl)
        if (label) {
          label.textContent = "Copied!"
          this.el.classList.add("text-success")
          setTimeout(() => {
            label.textContent = original
            this.el.classList.remove("text-success")
          }, 1600)
        }
      } catch (err) {
        console.error("Share failed:", err)
        if (label) label.textContent = "Failed"
      }
    })
  },
}

// Document-level copy handler. Works for both LiveView- and controller-
// rendered pages because it delegates on bubbling click events.
//
// Usage on any element:
//   <button data-copy="literal text">Copy</button>
//   <button data-copy-target="#some-element">Copy</button>
//
// Add a <span data-copy-label> child to get a transient "Copied!" label
// after a successful copy.
async function doCopy(el) {
  let text = el.dataset.copy
  if (!text && el.dataset.copyTarget) {
    const target = document.querySelector(el.dataset.copyTarget)
    if (target) text = target.innerText
  }
  if (!text) return
  const label = el.querySelector("[data-copy-label]")
  const original = label ? label.textContent : null
  try {
    if (navigator.clipboard && window.isSecureContext) {
      await navigator.clipboard.writeText(text)
    } else {
      const t = document.createElement("textarea")
      t.value = text
      t.style.position = "fixed"
      t.style.opacity = "0"
      document.body.appendChild(t)
      t.select()
      document.execCommand("copy")
      document.body.removeChild(t)
    }
    if (label) {
      label.textContent = "Copied!"
      el.classList.add("text-success")
      setTimeout(() => {
        label.textContent = original
        el.classList.remove("text-success")
      }, 1400)
    }
  } catch (err) {
    console.error("Copy failed:", err)
  }
}

document.addEventListener("click", (e) => {
  const btn = e.target.closest("[data-copy], [data-copy-target]")
  if (!btn) return
  e.preventDefault()
  doCopy(btn)
})

// LiveView hook stub — still useful when a button needs the LiveView
// lifecycle (e.g. to fire pushEvent after a successful copy).
const CopyButton = {
  mounted() {
    // No-op: the document-level handler above already wires clicks.
  },
}

// Tippy.js setup. One body-level delegator so tooltips survive LiveView
// re-renders without per-element binding. Three content sources:
//
//   data-tip="text"             plain string
//   data-tip-html="#tpl-id"     clone innerHTML of a hidden template element
//   data-tip-op="opcode_name"   look up window.__opcodeDocs[op] and build a card
//
function readOpcodeDocs() {
  const el = document.getElementById("opcode-docs")
  if (!el) return {}
  try {
    return JSON.parse(el.textContent) || {}
  } catch (_e) {
    return {}
  }
}

function escHtml(str) {
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
}

// Markdown-lite: backticks → <code>, **bold** → <strong>. Source string
// is HTML-escaped first so user-supplied content can never inject markup.
function inlineMd(str) {
  return escHtml(str)
    .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
    .replace(/`([^`]+)`/g, "<code>$1</code>")
}

function opcodeTipContent(op) {
  const docs = readOpcodeDocs()
  const entry = docs[op]
  if (!entry) {
    return `<div class="lua-tip"><div class="lua-tip-head"><code>${escHtml(op)}</code></div></div>`
  }
  const sig = entry.signature
    ? `<code class="lua-tip-sig">${escHtml(entry.signature)}</code>`
    : ""
  return `
    <div class="lua-tip">
      <div class="lua-tip-head"><code>${escHtml(op)}</code>${sig}</div>
      <div class="lua-tip-body">${inlineMd(entry.doc || "")}</div>
      <a class="lua-tip-link" href="/reference/opcodes#${encodeURIComponent(op)}">
        Full reference <span aria-hidden="true">→</span>
      </a>
    </div>
  `
}

// Wrap a plain data-tip string in the same `.lua-tip` card so glossary
// tips and opcode cards share visual styling.
function plainTipContent(str) {
  return `<div class="lua-tip"><div class="lua-tip-body">${inlineMd(str)}</div></div>`
}

tippy.setDefaultProps({
  theme: "lua",
  animation: "shift-away",
  delay: [120, 0],
  duration: [150, 100],
  allowHTML: true,
  appendTo: () => document.body,
})

delegate(document.body, {
  target: "[data-tip], [data-tip-html], [data-tip-op]",
  interactive: true,
  interactiveBorder: 12,
  maxWidth: 320,
  content(reference) {
    if (reference.dataset.tipOp) {
      return opcodeTipContent(reference.dataset.tipOp)
    }
    if (reference.dataset.tipHtml) {
      const sel = reference.dataset.tipHtml
      const tpl = sel.startsWith("#") ? document.querySelector(sel) : null
      return tpl ? tpl.innerHTML : ""
    }
    return reference.dataset.tip ? plainTipContent(reference.dataset.tip) : ""
  },
  onShow(instance) {
    // Don't show if there's no content to render.
    return !!instance.props.content
  },
})

const hooks = {...colocatedHooks, LuaEditor, ShareSnippet, CopyButton, BytecodeHighlight}

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  // The path lets the server bring back a page it had no room for.
  params: () => ({_csrf_token: csrfToken, path: window.location.pathname + window.location.search}),
  hooks: hooks,
})

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The filter of the standard library reference. The whole list is in the page,
// so filtering only hides what does not match every word typed.
const filterStdlib = input => {
  const page = input.closest("#stdlib")
  const words = input.value.toLowerCase().split(/\s+/).filter(Boolean)
  let matches = 0

  page.querySelectorAll("[data-stdlib-module]").forEach(section => {
    let shown = 0
    section.querySelectorAll("[data-stdlib-fn]").forEach(card => {
      card.hidden = !words.every(word => card.dataset.stdlibFn.includes(word))
      if (!card.hidden) shown += 1
    })
    section.hidden = shown === 0
    const link = page.querySelector(`[data-stdlib-module-link="${section.id}"]`)
    link.hidden = shown === 0
    link.querySelector("[data-count]").textContent = shown
    matches += shown
  })

  page.querySelector("[data-stdlib-empty]").hidden = matches > 0
  // The introduction steps aside so that the matches show under the box, also on a phone.
  page.querySelector("[data-stdlib-intro]").hidden = words.length > 0

  // Someone who typed from further down the page is brought to the first match.
  const results = page.querySelector("article")
  if (results.getBoundingClientRect().top < 0) results.scrollIntoView()
}

document.addEventListener("input", e => {
  if (e.target.matches("[data-stdlib-filter]")) filterStdlib(e.target)
})

// A browser going back to the page puts the typed words back in the box.
window.addEventListener("pageshow", () => {
  const input = document.querySelector("[data-stdlib-filter]")
  if (input?.value) filterStdlib(input)
})

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

// The examples of the standard library page. Each is text until Edit swaps it
// for a textarea, and nothing is sent until Run. One result is shown at a time,
// so the page holds no more than that however many examples have been run.
let exampleRunning = false

function exampleSource(box) {
  const editor = box.querySelector("textarea")
  return editor ? editor.value : box.querySelector("[data-example-view]").textContent
}

function editExample(box) {
  if (box.querySelector("textarea")) return
  const view = box.querySelector("[data-example-view]")
  const editor = document.createElement("textarea")
  editor.value = view.textContent
  editor.rows = editor.value.split("\n").length + 1
  editor.spellcheck = false
  editor.setAttribute("autocapitalize", "off")
  editor.setAttribute("autocomplete", "off")
  editor.setAttribute("aria-label", "Example of " + box.dataset.example)
  editor.className =
    "textarea textarea-bordered w-full font-mono text-base sm:text-xs leading-5 whitespace-pre"
  view.before(editor)
  view.hidden = true
  box.querySelector("[data-example-edit]").hidden = true
  box.querySelector("[data-example-reset]").hidden = false
  editor.focus()
}

function resetExample(box) {
  box.querySelector("textarea")?.remove()
  box.querySelector("[data-example-view]").hidden = false
  box.querySelector("[data-example-edit]").hidden = false
  box.querySelector("[data-example-reset]").hidden = true
  clearResult(box.querySelector("[data-example-result]"))
}

function clearResult(result) {
  result.replaceChildren()
  result.hidden = true
}

function showResult(result, parts) {
  result.replaceChildren(
    ...parts.map(([text, kind]) => {
      const line = document.createElement("pre")
      line.dataset.kind = kind
      line.textContent = text
      line.className =
        "rounded-field bg-base-300/40 p-3 mt-1 font-mono text-xs leading-5 whitespace-pre-wrap break-words max-h-64 overflow-auto " +
        (kind === "error" ? "text-error" : kind === "pass" ? "text-success" : kind === "note" ? "text-base-content/60" : "")
      return line
    })
  )
  result.hidden = false
}

// A `-->` comment in an example is a line it prints. Spacing is not compared.
function printsWhatItSays(source, output) {
  const words = (line) => line.split(/\s+/).filter(Boolean).join(" ")
  const said = [...source.matchAll(/-->(.*)$/gm)].map((match) => words(match[1]))
  const printed = output.split("\n").filter(Boolean).map(words)
  return said.length > 0 && said.join("\n") === printed.join("\n")
}

async function runExample(box) {
  if (exampleRunning) return
  exampleRunning = true
  const buttons = document.querySelectorAll("[data-example-run]")
  buttons.forEach((button) => (button.disabled = true))
  document.querySelectorAll("[data-example-result]").forEach(clearResult)
  const result = box.querySelector("[data-example-result]")
  const source = exampleSource(box)
  showResult(result, [["Running...", "note"]])
  try {
    const response = await fetch("/reference/stdlib/run", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        accept: "application/json",
        "x-csrf-token": document.querySelector("meta[name='csrf-token']").content,
      },
      // The server takes 20,000 bytes. One character past that is enough for
      // it to say a script is too long, whatever its length.
      body: JSON.stringify({name: box.dataset.example, source: source.slice(0, 20001)}),
    })
    if (response.status === 429 || response.status === 503) {
      showResult(result, [["The site is busy with requests like this one. Try again in a moment.", "error"]])
      return
    }
    if (!response.ok) throw new Error(response.status)
    const ran = await response.json()
    const parts = []
    if (ran.output) parts.push([ran.output, "output"])
    if (ran.returns.length) parts.push(["Returned: " + ran.returns.join(", "), "returns"])
    if (ran.error) parts.push([ran.error, "error"])
    if (ran.status === "ok" && printsWhatItSays(source, ran.output)) {
      parts.push(["Output matches the --> comments.", "pass"])
    }
    showResult(result, parts.length ? parts : [["No output.", "note"]])
  } catch (_error) {
    showResult(result, [["The script could not be sent. Reload the page and try again.", "error"]])
  } finally {
    exampleRunning = false
    buttons.forEach((button) => (button.disabled = false))
  }
}

document.addEventListener("click", (event) => {
  const button = event.target.closest("button")
  const box = button?.closest("[data-example]")
  if (!box) return
  if (button.hasAttribute("data-example-run")) runExample(box)
  if (button.hasAttribute("data-example-edit")) editExample(box)
  if (button.hasAttribute("data-example-reset")) resetExample(box)
})

document.addEventListener("keydown", (event) => {
  const box = event.target.closest?.("[data-example]")
  if (!box || event.key !== "Enter" || !(event.metaKey || event.ctrlKey)) return
  event.preventDefault()
  runExample(box)
})
