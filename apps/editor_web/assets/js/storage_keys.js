// Keys shared between hooks and the LiveSocket connect params.
export const FOLDER_STORAGE_KEY = "editor:last_folder_path"
export const FILE_STORAGE_KEY = "editor:last_file_path"
export const LLM_MODAL_OPEN_KEY = "editor:llm_modal_open"

// Legacy LLM payloads, cleared on boot so connect params stay small.
export const LEGACY_KEYS = [
  "editor:llm_response",
  "editor:llm_context",
  "editor:llm_question"
]

export function clearLegacyStorage() {
  for (const key of LEGACY_KEYS) {
    window.localStorage.removeItem(key)
  }
}
