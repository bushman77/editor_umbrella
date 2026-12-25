import {FILE_STORAGE_KEY} from "../storage_keys"

export default {
  mounted() {
    this.storageKey = this.el.dataset.storageKey
    this.input = this.el.querySelector("#folder-path")

    if (!this.input || !this.storageKey) return

    const savedPath = window.localStorage.getItem(this.storageKey)

    if (savedPath && savedPath !== this.input.value) {
      this.input.value = savedPath
      this.pushEvent("restore_path", {folder_path: savedPath})
    }

    this.onSubmit = () => {
      window.localStorage.setItem(this.storageKey, this.input.value)
      window.localStorage.removeItem(FILE_STORAGE_KEY)
    }

    this.el.addEventListener("submit", this.onSubmit)
  },

  destroyed() {
    if (this.onSubmit) {
      this.el.removeEventListener("submit", this.onSubmit)
    }
  }
}
