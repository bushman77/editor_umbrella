import {FILE_STORAGE_KEY, LLM_MODAL_OPEN_KEY, clearLegacyStorage} from "../storage_keys"

// Mirrors server-side selection state into localStorage. The server is the
// source of truth; this only seeds the next page load's connect params.
export default {
  mounted() {
    this.persist()
  },

  updated() {
    this.persist()
  },

  persist() {
    const selectedFilePath = this.el.dataset.selectedFilePath || ""
    const llmModalOpen = this.el.dataset.llmModalOpen || "false"

    if (selectedFilePath === "") {
      window.localStorage.removeItem(FILE_STORAGE_KEY)
    } else {
      window.localStorage.setItem(FILE_STORAGE_KEY, selectedFilePath)
    }

    window.localStorage.setItem(LLM_MODAL_OPEN_KEY, llmModalOpen)
    clearLegacyStorage()
  }
}
