import {EditorState} from "@codemirror/state"
import {EditorView, keymap, lineNumbers, highlightActiveLineGutter} from "@codemirror/view"
import {defaultKeymap, history, historyKeymap, indentWithTab} from "@codemirror/commands"
import {syntaxHighlighting, defaultHighlightStyle, bracketMatching} from "@codemirror/language"
import {javascript} from "@codemirror/lang-javascript"
import {html} from "@codemirror/lang-html"
import {elixir} from "codemirror-lang-elixir"
import {markdown} from "@codemirror/lang-markdown"

const EDIT_DEBOUNCE_MS = 200

// Factories stay lazy so unused languages cost nothing until matched.
const LANGUAGE_MATCHERS = [
  [/\.(ex|exs)$/i, elixir],
  [/\.(heex|html)$/i, html],
  [/\.(js|mjs|cjs)$/i, javascript],
  [/\.(md|markdown)$/i, markdown]
]

function languageExtension(path) {
  if (!path) return []

  const match = LANGUAGE_MATCHERS.find(([pattern]) => pattern.test(path))

  return match ? [match[1]()] : []
}

// Built once at module level; every EditorView instance reuses it instead of
// each setState re-deriving the style sheet.
const editorTheme = EditorView.theme({
  "&": {
    height: "100%",
    fontSize: "14px"
  },
  ".cm-scroller": {
    overflow: "auto",
    fontFamily: "ui-monospace, SFMono-Regular, Menlo, monospace"
  },
  ".cm-content": {
    minHeight: "100%",
    padding: "16px"
  },
  ".cm-gutters": {
    borderRight: "1px solid var(--color-base-300)",
    backgroundColor: "var(--color-base-200)"
  }
})

// Pushes are debounced so a typing burst sends one event, not one per
// keystroke. Every push carries its path, so the server can drop a flush
// that lands after the user has already switched files.
function scheduleEditPush(hook) {
  clearTimeout(hook.editTimer)
  hook.editTimer = setTimeout(() => flushEdit(hook), EDIT_DEBOUNCE_MS)
}

function flushEdit(hook) {
  clearTimeout(hook.editTimer)
  hook.editTimer = null

  if (hook.lastValue == null || hook.lastPushedValue === hook.lastValue) return

  hook.lastPushedValue = hook.lastValue
  hook.pushEvent("edit_file", {
    editor: {content: hook.lastValue, path: hook.lastPath}
  })
}

// The save button's form carries no content, so the server would save its own
// last-known buffer and could miss the final keystrokes. Intercept submits in
// the capture phase (before LiveView's handler), flush any pending edit push,
// and sync the hidden input so both save forms carry the freshest document.
const SAVE_FORM_IDS = new Set(["editor-save-form", "editor-form"])

function isSaveForm(target) {
  return target instanceof HTMLFormElement && SAVE_FORM_IDS.has(target.id)
}

function buildEditorExtensions(hook, path) {
  return [
    lineNumbers(),
    highlightActiveLineGutter(),
    history(),
    bracketMatching(),
    syntaxHighlighting(defaultHighlightStyle),
    keymap.of([indentWithTab, ...defaultKeymap, ...historyKeymap]),
    ...languageExtension(path),
    EditorView.lineWrapping,
    editorTheme,
    EditorView.updateListener.of((update) => {
      if (!update.docChanged) return

      hook.lastValue = update.state.doc.toString()
      scheduleEditPush(hook)
    })
  ]
}

export default {
  mounted() {
    this.lastValue = this.el.dataset.content || ""
    this.lastPath = this.el.dataset.path || ""
    this.lastPushedValue = this.lastValue
    this.editTimer = null

    this.view = new EditorView({
      state: EditorState.create({
        doc: this.lastValue,
        extensions: buildEditorExtensions(this, this.lastPath)
      }),
      parent: this.el
    })

    this.handleSaveSubmit = (event) => {
      if (!isSaveForm(event.target)) return

      flushEdit(this)

      const hidden = event.target.querySelector('input[name="editor[content]"]')
      if (hidden && this.lastValue != null) hidden.value = this.lastValue
    }

    document.addEventListener("submit", this.handleSaveSubmit, true)
  },

  updated() {
    if (!this.view) return

    const nextValue = this.el.dataset.content || ""
    const nextPath = this.el.dataset.path || ""

    if (nextPath !== this.lastPath) {
      // Flush first: the pending push is tagged with the old path, so the
      // server guard decides whether it still applies.
      flushEdit(this)

      this.lastPath = nextPath
      this.lastValue = nextValue
      this.lastPushedValue = nextValue

      this.view.setState(
        EditorState.create({
          doc: nextValue,
          extensions: buildEditorExtensions(this, nextPath)
        })
      )

      return
    }

    if (nextValue !== this.lastValue) {
      this.lastValue = nextValue
      this.lastPushedValue = nextValue

      this.view.dispatch({
        changes: {
          from: 0,
          to: this.view.state.doc.length,
          insert: nextValue
        }
      })
    }
  },

  destroyed() {
    // The component is going away (tab closed, file deleted). Push anything
    // unsent now, while the server-side selection is still current.
    flushEdit(this)

    if (this.editTimer) {
      clearTimeout(this.editTimer)
      this.editTimer = null
    }

    if (this.handleSaveSubmit) {
      document.removeEventListener("submit", this.handleSaveSubmit, true)
    }

    if (this.view) {
      this.view.destroy()
    }
  }
}
