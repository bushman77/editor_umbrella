import "phoenix_html"
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/editor_web"
import topbar from "../vendor/topbar"

import CodeEditor from "./hooks/code_editor"
import ContextMenu from "./hooks/context_menu"
import LlmComposer from "./hooks/llm_composer"
import FolderPathStorage from "./hooks/folder_path_storage"
import EditorShell from "./hooks/editor_shell"
import CopyCodeBlock from "./hooks/copy_code_block"
import {
  FOLDER_STORAGE_KEY,
  FILE_STORAGE_KEY,
  LLM_MODAL_OPEN_KEY,
  clearLegacyStorage
} from "./storage_keys"

clearLegacyStorage()

const Hooks = {
  CodeEditor,
  FileExplorerContextMenu: ContextMenu,
  LlmComposer,
  FolderPathStorage,
  EditorShell,
  CopyCodeBlock
}

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")

const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: () => ({
    _csrf_token: csrfToken,
    stored_folder_path: window.localStorage.getItem(FOLDER_STORAGE_KEY),
    stored_file_path: window.localStorage.getItem(FILE_STORAGE_KEY),
    stored_llm_modal_open: window.localStorage.getItem(LLM_MODAL_OPEN_KEY)
  }),
  hooks: {...colocatedHooks, ...Hooks}
})

topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", () => topbar.show(300))
window.addEventListener("phx:page-loading-stop", () => topbar.hide())

liveSocket.connect()
window.liveSocket = liveSocket

if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    reloader.enableServerLogs()

    let keyDown
    window.addEventListener("keydown", (e) => (keyDown = e.key))
    window.addEventListener("keyup", () => (keyDown = null))
    window.addEventListener(
      "click",
      (e) => {
        if (keyDown === "c") {
          e.preventDefault()
          e.stopImmediatePropagation()
          reloader.openEditorAtCaller(e.target)
        } else if (keyDown === "d") {
          e.preventDefault()
          e.stopImmediatePropagation()
          reloader.openEditorAtDef(e.target)
        }
      },
      true
    )

    window.liveReloader = reloader
  })
}
