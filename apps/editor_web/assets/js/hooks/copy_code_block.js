export default {
  mounted() {
    this.handleCopy = () => {
      const code = this.el.dataset.code || this.el.textContent || ""
      navigator.clipboard.writeText(code)
    }

    this.el.addEventListener("editor:copy", this.handleCopy)
  },

  destroyed() {
    this.el.removeEventListener("editor:copy", this.handleCopy)
  }
}
