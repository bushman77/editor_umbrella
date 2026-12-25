export default {
  mounted() {
    this.handleEvent("editor:clear_llm_input", () => {
      this.el.querySelector("#llm-question").value = ""
    })

    this.onPaste = (event) => {
      const input = this.el.querySelector('input[type="file"]')
      const image = Array.from(event.clipboardData?.files || []).find((file) =>
        file.type.startsWith("image/")
      )

      if (!input || input.disabled || !image) return

      event.preventDefault()
      this.upload("llm_image", [image])
    }

    this.el.addEventListener("paste", this.onPaste)
  },

  destroyed() {
    this.el.removeEventListener("paste", this.onPaste)
  }
}
