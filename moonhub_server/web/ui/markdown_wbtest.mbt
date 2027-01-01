///|
test "Markdown inline content escapes HTML and excludes active URL schemes" {
  assert_eq(
    markdown_html("See <script>bad</script> & `x<y`"),
    "<p>See &lt;script&gt;bad&lt;/script&gt; &amp; <code>x&lt;y</code></p>\n",
  )
  assert_true(
    markdown_html("[run](https://example.com/?x=1&y=2)").contains(
      "href=\"https://example.com/?x=1&amp;y=2\"",
    ),
  )
  for
    url in [
      "javascript:alert", "data:text/html,test", "//evil.example", "/\\evil.example",
      "https://example.com/a b",
    ] {
    assert_false(markdown_link(url))
    assert_true(!markdown_html("[link](<\{url}>)").contains("<a "))
  }
  assert_eq(
    markdown_html("**Strong** 😀"),
    "<p><strong>Strong</strong> 😀</p>\n",
  )
}

///|
test "managed images render safely and reject arbitrary origins and data" {
  let id = "".pad_start(64, 'a')
  let html = markdown_html("![<test>](/alice/demo/attachments/\{id})")
  assert_true(html.contains("<img src=\"/alice/demo/attachments/\{id}\""))
  assert_true(html.contains("alt=\"&lt;test&gt;\""))
  // External HTTPS images route exclusively through the signed same-origin proxy.
  let remote = markdown_html("![test](https://outside.example/image.png)")
  assert_true(remote.contains("<img src=\"/-/external-image?url="))
  assert_true(remote.contains("&amp;sig="))
  assert_false(remote.contains("src=\"https://outside.example/image.png\""))
  for
    url in [
      "data:image/svg+xml;base64,PHN2Zz4=", "http://outside.example/image.png", "https://user:pass@outside.example/image.png",
      "https://127.0.0.1/image.png", "https://localhost/image.png", "https://outside.example:8443/image.png",
      "/alice/demo/attachments/../secret",
    ] {
    assert_false(markdown_html("![test](\{url})").contains("<img"), msg=url)
  }
}

///|
test "Markdown links issue and MR references within the supplied repository" {
  let repo = Some(@domain.RepoId::{ owner: "alice", name: "demo", })
  assert_eq(
    markdown_html("See #34, (!12).", repo~),
    "<p>See <a href=\"/alice/demo/issues/34\" rel=\"nofollow noreferrer\">#34</a>, (<a href=\"/alice/demo/merge-requests/12\" rel=\"nofollow noreferrer\">!12</a>).</p>\n",
  )
  assert_true(
    markdown_html("参考#34，合并!12。😀 #2", repo~).contains(
      "href=\"/alice/demo/issues/34\"",
    ),
  )
  assert_true(
    markdown_html("**#34 and !12**", repo~).contains(
      "<strong><a href=\"/alice/demo/issues/34\"",
    ),
  )
  assert_eq(markdown_html("#34 !12"), "<p>#34 !12</p>\n")
  assert_true(
    markdown_html("#34", repo=Some({ owner: "workshop", name: "other", })).contains(
      "href=\"/workshop/other/issues/34\"",
    ),
  )
}

///|
test "Markdown references require standalone canonical positive Int64 numbers" {
  let repo = Some(@domain.RepoId::{ owner: "alice", name: "demo", })
  for
    value in [
      "#0 !0 #01 !012 # ! #-1 !-1", "#9223372036854775808 !999999999999999999999999999999",
      "abc#34 name!12 #34abc !12_branch #34/other #34-other", "https://example.com/#34 /files/#34 user@example.com!12",
      "https://example.com/?id=#34 https://example.com:1234 https://example.com/:#34",
      "HTTPS://example.com/:#34 HTTP://example.com/:!12 MAILTO:name:#34", "other/repo#34 other/repo!12 ##34 !!12 #34#56",
    ] {
    assert_false(markdown_html(value, repo~).contains("<a "), msg=value)
  }
  assert_true(
    markdown_html("#9223372036854775807", repo~).contains(
      "href=\"/alice/demo/issues/9223372036854775807\"",
    ),
  )
}

///|
test "Markdown references preserve inline code existing links images and escapes" {
  let repo = Some(@domain.RepoId::{ owner: "alice", name: "demo", })
  assert_eq(markdown_html("`#34 !12`", repo~), "<p><code>#34 !12</code></p>\n")
  assert_eq(
    markdown_html("[#34 **!12**](https://example.com/#34)", repo~),
    "<p><a href=\"https://example.com/#34\" rel=\"nofollow noreferrer\">#34 <strong>!12</strong></a></p>\n",
  )
  for value in ["``#34 ` !12``", "```#34 `` !12```"] {
    let html = markdown_html(value, repo~)
    assert_true(html.has_prefix("<p><code>"))
    assert_false(html.contains("<a "))
  }
  assert_true(markdown_html("`` #34", repo~).contains("/issues/34"))
  let id = "".pad_start(64, 'a')
  let image = markdown_html("![#34 !12](/alice/demo/attachments/\{id})", repo~)
  assert_true(image.contains("alt=\"#34 !12\""))
  assert_false(image.contains("/issues/"))
  assert_false(image.contains("/merge-requests/"))
  assert_eq(markdown_html("\\#34 \\!12", repo~), "<p>#34 !12</p>\n")
  assert_true(
    markdown_html("<script>#34</script> &", repo~).has_prefix(
      "<p>&lt;script&gt;",
    ),
  )
  assert_false(
    markdown_html("<script>#34</script> &", repo~).contains("<script>"),
  )
}

///|
async test "Markdown block references share context and fenced code stays literal" {
  let buffer = PageBuffer::{ bytes: @buffer.Buffer(), }
  let responder = @moonback.Responder((_, _) => {
    (buffer : &@moonback.WriteFlusher)
  })
  responder.send_html(
    markdown(
      "# References #34\n\n- See !12\n\n> Related #56\n\n```text\n#78 !90\n```\n\nDone #21",
      repo=Some({ owner: "alice", name: "demo", }),
    ),
  )
  let html = @utf8.decode(buffer.bytes.to_bytes())
  for number in ["34", "56", "21"] {
    assert_true(html.contains("href=\"/alice/demo/issues/\{number}\""))
  }
  assert_true(html.contains("href=\"/alice/demo/merge-requests/12\""))
  assert_true(
    html.contains("<pre><code class=\"language-text\">#78 !90\n</code></pre>"),
  )
  assert_false(html.contains("/issues/78"))
  assert_false(html.contains("/merge-requests/90"))
}

///|
test "CommonMark renders setext headings, nested lists and reference links" {
  let source =
    #|Overview
    #|========
    #|
    #|- An _item_
    #|  - See _#23_ and [the guide][guide].
    #|
    #|[guide]: https://example.com/guide 'A "quoted" title'
  let html = markdown_html(source, repo=Some({ owner: "alice", name: "demo", }))
  assert_true(html.has_prefix("<h2>Overview</h2>\n"))
  assert_true(html.contains("<ul>\n<li>An <em>item</em>\n<ul>"))
  assert_true(
    html.contains(
      "<em><a href=\"/alice/demo/issues/23\" rel=\"nofollow noreferrer\">#23</a></em>",
    ),
  )
  assert_true(
    html.contains(
      "<a href=\"https://example.com/guide\" rel=\"nofollow noreferrer\" title=\"A &quot;quoted&quot; title\">the guide</a>",
    ),
  )
}

///|
test "Markdown renders pipe tables with inline code" {
  let source =
    #|| API | Description |
    #|| --- | --- |
    #|| `general_category(Char) -> GeneralCategory` | Look up the category. |
  let html = markdown_html(source, repo=Some({ owner: "alice", name: "demo", }))
  assert_true(html.contains("<table>"))
  assert_true(html.contains("<th>API</th>\n<th>Description</th>"))
  assert_true(
    html.contains(
      "<td><code>general_category(Char) -&gt; GeneralCategory</code></td>\n<td>Look up the category.</td>",
    ),
  )
}

///|
test "CommonMark links and images retain MoonHub destination rules" {
  let source =
    #|[blocked][url] <javascript:example> ![remote][image]
    #|
    #|[url]: jav&#x61;script:example
    #|[image]: http://example.com/image.png
  assert_eq(markdown_html(source), "<p>blocked javascript:example remote</p>\n")
  let badge = markdown_html(
    "[![Build](https://img.shields.io/badge/build-passing-green \"CI\")](https://example.org/build)",
  )
  assert_true(
    badge.contains(
      "<a href=\"https://example.org/build\" rel=\"nofollow noreferrer\"><img src=\"/-/external-image?url=",
    ),
  )
  assert_true(badge.contains("alt=\"Build\""))
  assert_true(badge.contains("title=\"CI\""))
  assert_false(badge.contains("src=\"https://img.shields.io"))
  let url = "/alice/demo/attachments/" + "".pad_start(64, 'a')
  assert_eq(
    markdown_html("[![**diagram**][image]](/alice/demo)\n\n[image]: \{url}"),
    "<p><a href=\"/alice/demo\" rel=\"nofollow noreferrer\"><img src=\"\{url}\" alt=\"diagram\" loading=\"lazy\" decoding=\"async\"></a></p>\n",
  )
}

///|
test "Repository references use literal source markers in CommonMark text" {
  let source = "参考😀 #34 &amp; \\!12 &#35;56 and !78"
  assert_eq(
    markdown_html(source, repo=Some({ owner: "alice", name: "demo", })),
    "<p>参考😀 <a href=\"/alice/demo/issues/34\" rel=\"nofollow noreferrer\">#34</a> &amp; !12 #56 and <a href=\"/alice/demo/merge-requests/78\" rel=\"nofollow noreferrer\">!78</a></p>\n",
  )
}

///|
test "Repository-relative Markdown images resolve at the viewed commit and reject escapes" {
  let sha = "".pad_start(40, 'a')
  let repo : @domain.RepoId = { owner: "alice", name: "demo", }
  let docs_ctx = Some(MarkdownFileContext::{
    repo,
    commit_sha: sha,
    directory: "docs",
  })
  let html = markdown_html(
    "![Setup](./images/setup.png \"Install\") ![Space](<./images/my setup.png>) ![Parent](../assets/logo.png) [![Badge](./images/badge.png)](https://example.org/build)",
    repo=Some(repo),
    file_context=docs_ctx,
  )
  assert_true(
    html.contains(
      "<img src=\"/alice/demo/raw-image/\{sha}/docs/images/setup.png\" alt=\"Setup\" loading=\"lazy\" decoding=\"async\" title=\"Install\">",
    ),
  )
  assert_true(
    html.contains(
      "<img src=\"/alice/demo/raw-image/\{sha}/docs/images/my%20setup.png\" alt=\"Space\"",
    ),
  )
  assert_true(
    html.contains(
      "<img src=\"/alice/demo/raw-image/\{sha}/assets/logo.png\" alt=\"Parent\"",
    ),
  )
  assert_true(
    html.contains(
      "<a href=\"https://example.org/build\" rel=\"nofollow noreferrer\"><img src=\"/alice/demo/raw-image/\{sha}/docs/images/badge.png\" alt=\"Badge\"",
    ),
  )
  // Comments / contexts without file_context never resolve relative paths.
  let no_ctx = markdown_html("![Setup](./images/setup.png)", repo=Some(repo))
  assert_false(no_ctx.contains("<img"))
  assert_true(no_ctx.contains("Setup"))
  // Path escapes (plain and encoded), leading slashes, and unsafe schemes are rejected.
  for
    bad in [
      "../../etc/passwd", "%2e%2e/%2e%2e/secret.png", "%2e%2e%2fsecret.png", "..\\secret.png",
      "/alice/demo/blob/master/a.png", "javascript:alert(1)", "http://evil.example/x.png",
      "https://user@evil.example/x.png", "https://internal.local/x.png",
    ] {
    let rendered = markdown_html(
      "![Bad](<\{bad}>)",
      repo=Some(repo),
      file_context=docs_ctx,
    )
    assert_false(rendered.contains("<img"), msg=bad)
  }
}

///|
test "Sized HTML img tags use strict allowlist, fresh escaping, and shared source policy" {
  let sha = "".pad_start(40, 'b')
  let repo : @domain.RepoId = { owner: "alice", name: "demo", }
  let ctx = Some(MarkdownFileContext::{
    repo,
    commit_sha: sha,
    directory: "docs",
  })
  let att_id = "".pad_start(64, 'c')
  let att_url = "/alice/demo/attachments/\{att_id}"
  // Standalone sized HTML <img> and attachment <img> (without file_context).
  let standalone = markdown_html(
    "<img src=\"./images/logo.png\" alt=\"Logo\" title=\"Brand\" width=\"160\" height=\"80\">",
    repo=Some(repo),
    file_context=ctx,
  )
  assert_true(
    standalone.contains(
      "<img src=\"/alice/demo/raw-image/\{sha}/docs/images/logo.png\" alt=\"Logo\" loading=\"lazy\" decoding=\"async\" title=\"Brand\" width=\"160\" height=\"80\">",
    ),
  )
  let att_img = markdown_html(
    "<img src=\"\{att_url}\" alt='Say \"hi\" &amp; &lt;ok&gt;' width=\"240\" />",
    repo=Some(repo),
  )
  assert_true(
    att_img.contains(
      "<img src=\"\{att_url}\" alt=\"Say &quot;hi&quot; &amp; &lt;ok&gt;\" loading=\"lazy\" decoding=\"async\" width=\"240\">",
    ),
  )
  // Inside a Markdown link, no nested <a> is emitted.
  let linked = markdown_html(
    "[<img src=\"./images/logo.png\" alt=\"Logo\" width=\"120\">](https://example.org)",
    repo=Some(repo),
    file_context=ctx,
  )
  assert_true(
    linked.contains(
      "<a href=\"https://example.org\" rel=\"nofollow noreferrer\"><img src=\"/alice/demo/raw-image/\{sha}/docs/images/logo.png\" alt=\"Logo\" loading=\"lazy\" decoding=\"async\" width=\"120\"></a>",
    ),
  )
  // Mixed-case attributes and dangerous attributes are stripped; invalid dimensions omitted.
  let stripped = markdown_html(
    "<IMG SRC=\"./images/logo.png\" ALT=\"Clean\" WIDTH=\"160\" HEIGHT=\"0\" ONERROR=\"alert(1)\" ONLOAD=\"evil()\" STYLE=\"width:9999px\" SRCSET=\"https://evil/x.png 2x\" DATA-X=\"1\">",
    repo=Some(repo),
    file_context=ctx,
  )
  assert_true(stripped.contains("width=\"160\""))
  assert_false(stripped.contains("height="))
  assert_false(stripped.to_lower().contains("onerror"))
  assert_false(stripped.to_lower().contains("onload"))
  assert_false(stripped.to_lower().contains("style="))
  assert_false(stripped.to_lower().contains("srcset"))
  assert_false(stripped.to_lower().contains("data-x"))
  // External HTTPS HTML <img> tags route through the signed same-origin proxy too.
  let proxied_html_img = markdown_html(
    "<img src=\"https://cdn.example/shot.png\" alt=\"Remote\" width=\"320\">",
    repo=Some(repo),
    file_context=ctx,
  )
  assert_true(proxied_html_img.contains("<img src=\"/-/external-image?url="))
  assert_true(proxied_html_img.contains("width=\"320\""))
  assert_false(
    proxied_html_img.contains("src=\"https://cdn.example/shot.png\""),
  )
  // Entity-encoded unsafe schemes, disallowed origins, duplicate src, and malformed tags produce no <img> or executable markup.
  for
    attack in [
      "<img src=\"&#106;&#97;&#118;&#97;&#115;&#99;&#114;&#105;&#112;&#116;&#58;alert(1)\" alt=\"XSS\">",
      "<img src=\"&#x6a;avascript:alert(1)\" alt=\"HexXSS\">", "<img src=\"http://evil.example/track.png\" alt=\"PlainHttp\">",
      "<img src=\"https://user:pass@evil.example/track.png\" alt=\"Creds\">", "<img src=\"./images/logo.png\" src=\"https://evil.example/b.png\" alt=\"Dup\">",
      "<img src=\"./images/logo.png\" alt=\"unclosed>",
    ] {
    let rendered = markdown_html(attack, repo=Some(repo), file_context=ctx)
    assert_false(rendered.contains("<img"), msg=attack)
    assert_false(rendered.contains("<script"), msg=attack)
  }
  // Images mixed with disallowed HTML escape disallowed tags while keeping safe <img> rendering.
  let mixed_script = markdown_html(
    "<img src=\"./images/logo.png\" alt=\"Logo\"><script>alert(1)</script>",
    repo=Some(repo),
    file_context=ctx,
  )
  assert_false(mixed_script.contains("<script"))
  assert_true(mixed_script.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
  assert_true(
    mixed_script.contains(
      "<img src=\"/alice/demo/raw-image/\{sha}/docs/images/logo.png\"",
    ),
  )
  let mixed_div = markdown_html(
    "<div><img src=\"./images/logo.png\" alt=\"Logo\"></div>",
    repo=Some(repo),
    file_context=ctx,
  )
  assert_false(mixed_div.contains("<div>"))
  assert_true(mixed_div.contains("&lt;div&gt;"))
}
