// Runs in the Safari page when you share it to Jarvis: hands over the link, title, any highlighted
// text and the readable article text, so the assistant sees exactly what you were reading
// (including pages it couldn't fetch itself, like paywalled or signed-in ones).
var ExtensionPreprocessingJS = {
  run: function (args) {
    var selection = "";
    try { selection = String(window.getSelection ? window.getSelection() : ""); } catch (e) {}
    var root = document.querySelector("article") || document.querySelector("main") || document.querySelector("[role=main]") || document.body;
    var text = "";
    try { text = root ? root.innerText : ""; } catch (e) {}
    if (text.length < 400 && document.body) { try { text = document.body.innerText; } catch (e) {} }
    var canonical = document.querySelector("link[rel=canonical]");
    args.completionFunction({
      url: (canonical && canonical.href) || document.URL,
      title: document.title || "",
      selection: selection.slice(0, 8000),
      text: (text || "").slice(0, 120000)
    });
  },
  finalize: function (args) {}
};
