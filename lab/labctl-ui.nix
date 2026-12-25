labctl:
labctl.overrideAttrs (old: {
  postPatch = (old.postPatch or "") + ''
    substituteInPlace internal/browser/ceremony.go --replace-fail \
      '`<dt>Digest</dt><dd><code>([0-9a-f]{64})</code>`' \
      '`data-copy="([0-9a-f]{64})"`'
    substituteInPlace internal/browser/browser.go --replace-fail \
      '`(?s)<section>\s*<p>([^<]*)</p>`' \
      '`(?s)<section class="mb-pane">.*?<p class="mb-body">([^<]*)</p>`'
  '';
})
