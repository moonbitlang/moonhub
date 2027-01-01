///|
fn markdown_escape(value : String) -> String {
  value
  .replace_all(old="&", new="&amp;")
  .replace_all(old="<", new="&lt;")
  .replace_all(old=">", new="&gt;")
  .replace_all(old="\"", new="&quot;")
  .replace_all(old="'", new="&#39;")
}

///|
fn markdown_link(value : String) -> Bool {
  !value.is_empty() &&
  value.iter().all(ch => ch.to_int() > 32 && ch.to_int() != 127) &&
  !value.contains("\\") &&
  (
    value.has_prefix("https://") ||
    value.has_prefix("http://") ||
    value.has_prefix("mailto:") ||
    value.has_prefix("#") ||
    (value.has_prefix("/") && !value.has_prefix("//"))
  )
}

///|
pub(all) struct MarkdownFileContext {
  repo : @domain.RepoId
  commit_sha : String
  directory : String
}

///|
fn is_hex_sha(value : String) -> Bool {
  value.length() == 40 &&
  value.iter().all(c => c.is_ascii_digit() || (c >= 'a' && c <= 'f'))
}

///|
fn has_encoded_forbidden_path_byte(value : String) -> Bool {
  let bytes = value.to_array()
  let mut i = 0
  while i < bytes.length() {
    if bytes[i] == '%' {
      if i + 2 >= bytes.length() {
        return true
      }
      let hi = @cmark_char.to_ascii_lower(bytes[i + 1])
      let lo = @cmark_char.to_ascii_lower(bytes[i + 2])
      if (hi == '0' && lo == '0') ||
        (hi == '2' && lo == 'f') ||
        (hi == '5' && lo == 'c') {
        return true
      }
      i += 3
    } else {
      i += 1
    }
  }
  false
}

///|
fn resolve_repo_relative_image_url(
  raw : String,
  ctx : MarkdownFileContext,
) -> String? {
  guard is_hex_sha(ctx.commit_sha) else { return None }
  let trimmed = raw.trim().to_owned()
  guard !trimmed.is_empty() && trimmed.length() <= 2048 else { return None }
  guard !trimmed.has_prefix("/") &&
    !trimmed.has_prefix("#") &&
    !trimmed.has_prefix("?") &&
    !trimmed.contains("\\") &&
    !trimmed.contains("?") &&
    !trimmed.contains("#") &&
    !trimmed.iter().any(ch => ch.to_int() < 32 || ch.to_int() == 127) &&
    !has_encoded_forbidden_path_byte(trimmed) else {
    return None
  }
  // Reject any URL with a scheme (colon before the first slash).
  let first_slash = trimmed.find("/")
  if trimmed.find(":") is Some(colon) {
    match first_slash {
      None => return None
      Some(slash) if colon < slash => return None
      _ => ()
    }
  }
  let stack : Array[String] = []
  if !ctx.directory.is_empty() {
    for part in ctx.directory.split("/") {
      let segment = part.to_owned()
      if !segment.is_empty() && segment != "." {
        guard segment != ".." else { return None }
        stack.push(segment)
      }
    }
  }
  for raw_part in trimmed.split("/") {
    let raw_segment = raw_part.to_owned()
    guard !raw_segment.is_empty() else { return None }
    let decoded = @percent.decode(raw_segment) catch { _ => return None }
    guard !decoded.is_empty() &&
      !decoded.contains("/") &&
      !decoded.contains("\\") &&
      !decoded.iter().any(ch => ch.to_int() < 32 || ch.to_int() == 127) else {
      return None
    }
    if decoded == "." {
      continue
    } else if decoded == ".." {
      if stack.is_empty() {
        return None
      }
      ignore(stack.pop())
    } else {
      stack.push(decoded)
    }
  }
  guard !stack.is_empty() else { return None }
  let resolved_path = stack.join("/")
  guard @domain.valid_repo_path(resolved_path) else { return None }
  Some(
    "\{repo_link(ctx.repo)}/raw-image/\{ctx.commit_sha}/\{url_escape_path(resolved_path)}",
  )
}

///|
// Restrict inline images to repository attachment paths, repository-relative
// paths at the viewed commit, or privacy-preserving proxied HTTPS image URLs.
fn resolve_markdown_image_url(
  value : String,
  file_context : MarkdownFileContext?,
) -> String? {
  if markdown_image_url(value) {
    return Some(value)
  }
  if file_context is Some(ctx) {
    if resolve_repo_relative_image_url(value, ctx) is Some(repo_url) {
      return Some(repo_url)
    }
  }
  resolve_external_image_url(value)
}

///|
fn markdown_image_url(value : String) -> Bool {
  let parts = value.split("/").collect()
  parts.length() == 5 &&
  parts[0].is_empty() &&
  @domain.valid_name_key(parts[1].to_owned()) &&
  @domain.valid_repo_name(parts[2].to_owned()) &&
  parts[3] == "attachments" &&
  parts[4].length() == 64 &&
  parts[4].iter().all(c => c.is_ascii_digit() || (c >= 'a' && c <= 'f'))
}

///|
priv struct HtmlImgTag {
  src : String
  alt : String
  title : String?
  width : Int32?
  height : Int32?
}

///|
fn is_html_space(ch : Char) -> Bool {
  ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '\u{0c}'
}

///|
fn decode_html_entities(input : String) -> String? {
  let chars = input.to_array()
  let out = StringBuilder()
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '&' {
      let mut semi = -1
      let limit = Int32::min(chars.length(), i + 16)
      for j in (i + 1)..<limit {
        if chars[j] == ';' {
          semi = j
          break
        }
        if chars[j] == '&' || is_html_space(chars[j]) {
          break
        }
      }
      if semi > i + 1 {
        let entity = String::from_array(chars[i + 1:semi].to_owned())
        let decoded : String? = if entity.has_prefix("#x") ||
          entity.has_prefix("#X") {
          let hex = entity[2:].to_owned()
          if hex.is_empty() || hex.length() > 6 {
            None
          } else {
            let mut value = 0
            let mut valid = true
            for ch in hex {
              let lower = @cmark_char.to_ascii_lower(ch)
              let digit = if lower >= '0' && lower <= '9' {
                lower.to_int() - 48
              } else if lower >= 'a' && lower <= 'f' {
                lower.to_int() - 87
              } else {
                valid = false
                0
              }
              value = value * 16 + digit
            }
            if !valid || value == 0 {
              return None
            }
            if value > 0x10FFFF || (value >= 0xD800 && value <= 0xDFFF) {
              return None
            }
            Some(value.unsafe_to_char().to_string())
          }
        } else if entity.has_prefix("#") {
          let dec = entity[1:].to_owned()
          if dec.is_empty() || dec.length() > 7 {
            None
          } else {
            let mut value = 0
            let mut valid = true
            for ch in dec {
              if ch >= '0' && ch <= '9' {
                value = value * 10 + (ch.to_int() - 48)
              } else {
                valid = false
              }
            }
            if !valid || value == 0 {
              return None
            }
            if value > 0x10FFFF || (value >= 0xD800 && value <= 0xDFFF) {
              return None
            }
            Some(value.unsafe_to_char().to_string())
          }
        } else {
          match entity.to_lower() {
            "amp" => Some("&")
            "lt" => Some("<")
            "gt" => Some(">")
            "quot" => Some("\"")
            "apos" => Some("'")
            "nbsp" => Some("\u00A0")
            _ => None
          }
        }
        if decoded is Some(text) {
          out.write_string(text)
          i = semi + 1
          continue
        }
      }
    }
    if chars[i] == '\u0000' {
      return None
    }
    out.write_char(chars[i])
    i += 1
  }
  Some(out.to_string())
}

///|
fn parse_positive_img_dimension(raw : String) -> Int32? {
  let trimmed = raw.trim().to_owned()
  guard !trimmed.is_empty() && trimmed.length() <= 5 else { return None }
  let mut value = 0
  for ch in trimmed {
    guard ch >= '0' && ch <= '9' else { return None }
    value = value * 10 + (ch.to_int() - 48)
  }
  guard value >= 1 && value <= 4096 else { return None }
  Some(value)
}

///|
// Parse a standalone or inline HTML <img> tag with a strict state-machine
// tokenizer. Rejects malformed tags, trailing markup, duplicate src
// attributes, and discards all non-allowlisted attributes.
fn parse_html_img_tag(raw : String) -> HtmlImgTag? {
  let trimmed = raw.trim().to_owned()
  let chars = trimmed.to_array()
  let n = chars.length()
  guard n >= 5 &&
    chars[0] == '<' &&
    @cmark_char.to_ascii_lower(chars[1]) == 'i' &&
    @cmark_char.to_ascii_lower(chars[2]) == 'm' &&
    @cmark_char.to_ascii_lower(chars[3]) == 'g' else {
    return None
  }
  let mut i = 4
  guard i < n && (is_html_space(chars[i]) || chars[i] == '/' || chars[i] == '>') else {
    return None
  }
  let mut src : String? = None
  let mut alt : String? = None
  let mut title : String? = None
  let mut width : Int32? = None
  let mut height : Int32? = None
  let mut seen_width = false
  let mut seen_height = false
  while i < n {
    while i < n && is_html_space(chars[i]) {
      i += 1
    }
    guard i < n else { return None }
    if chars[i] == '>' {
      guard i + 1 == n else { return None }
      break
    }
    if chars[i] == '/' {
      guard i + 2 == n && chars[i + 1] == '>' else { return None }
      break
    }
    let name_start = i
    while i < n &&
          !is_html_space(chars[i]) &&
          chars[i] != '=' &&
          chars[i] != '/' &&
          chars[i] != '>' {
      if chars[i] == '<' ||
        chars[i] == '"' ||
        chars[i] == '\'' ||
        chars[i].to_int() < 32 ||
        chars[i].to_int() == 127 {
        return None
      }
      i += 1
    }
    guard i > name_start else { return None }
    let attr_name = String::from_array(chars[name_start:i].to_owned()).to_lower()
    while i < n && is_html_space(chars[i]) {
      i += 1
    }
    let raw_value = if i < n && chars[i] == '=' {
      i += 1
      while i < n && is_html_space(chars[i]) {
        i += 1
      }
      guard i < n else { return None }
      if chars[i] == '"' || chars[i] == '\'' {
        let quote = chars[i]
        i += 1
        let val_start = i
        while i < n && chars[i] != quote {
          i += 1
        }
        guard i < n && chars[i] == quote else { return None }
        let value = String::from_array(chars[val_start:i].to_owned())
        i += 1
        value
      } else {
        let val_start = i
        while i < n && !is_html_space(chars[i]) && chars[i] != '>' {
          if chars[i] == '/' && i + 1 < n && chars[i + 1] == '>' {
            break
          }
          if chars[i] == '"' ||
            chars[i] == '\'' ||
            chars[i] == '<' ||
            chars[i] == '=' ||
            chars[i] == '`' {
            return None
          }
          i += 1
        }
        guard i > val_start else { return None }
        String::from_array(chars[val_start:i].to_owned())
      }
    } else {
      ""
    }
    guard decode_html_entities(raw_value) is Some(decoded) else { return None }
    match attr_name {
      "src" => {
        if src is Some(_) {
          return None
        }
        src = Some(decoded)
      }
      "alt" => if alt is None { alt = Some(decoded) }
      "title" => if title is None { title = Some(decoded) }
      "width" =>
        if !seen_width {
          seen_width = true
          width = parse_positive_img_dimension(decoded)
        }
      "height" =>
        if !seen_height {
          seen_height = true
          height = parse_positive_img_dimension(decoded)
        }
      _ => ()
    }
  }
  guard src is Some(src_val) else { return None }
  Some({ src: src_val, alt: alt.unwrap_or(""), title, width, height, })
}

///|
fn write_safe_img(
  ctx : @cmark_renderer.Context,
  url : String,
  alt : String,
  title : String?,
  width : Int32?,
  height : Int32?,
  in_link_label : Bool,
) -> Unit {
  let escaped_url = markdown_escape(url)
  if !in_link_label {
    ctx.string(
      "<a href=\"\{escaped_url}\" target=\"_blank\" rel=\"noopener noreferrer\">",
    )
  }
  ctx.string(
    "<img src=\"\{escaped_url}\" alt=\"\{markdown_escape(alt)}\" loading=\"lazy\" decoding=\"async\"",
  )
  if title is Some(t) && !t.is_empty() {
    ctx.string(" title=\"\{markdown_escape(t)}\"")
  }
  if width is Some(w) {
    ctx.string(" width=\"\{w.to_string()}\"")
  }
  if height is Some(h) {
    ctx.string(" height=\"\{h.to_string()}\"")
  }
  ctx.char('>')
  if !in_link_label {
    ctx.string("</a>")
  }
}

///|
fn render_html_img(
  ctx : @cmark_renderer.Context,
  raw : String,
  file_context : MarkdownFileContext?,
  in_link_label : Bool,
) -> Bool {
  guard parse_html_img_tag(raw) is Some(tag) else { return false }
  match resolve_markdown_image_url(tag.src, file_context) {
    Some(safe_url) =>
      write_safe_img(
        ctx,
        safe_url,
        tag.alt,
        tag.title,
        tag.width,
        tag.height,
        in_link_label,
      )
    None => if !tag.alt.is_empty() { ctx.string(markdown_escape(tag.alt)) }
  }
  true
}

///|
// Only standalone, canonical positive Int64 values are resource numbers.
fn markdown_reference_length(value : StringView) -> Int32? {
  guard value.length() > 1 && value[1] >= '1' && value[1] <= '9' else {
    return None
  }
  let mut end = 1
  let mut number = 0L
  while end < value.length() && value[end] >= '0' && value[end] <= '9' {
    let digit = (value[end].to_int() - 48).to_int64()
    guard number <= (9223372036854775807L - digit) / 10L else { return None }
    number = number * 10L + digit
    end += 1
  }
  if end < value.length() &&
    value[end] is ('a'..<='z' | 'A'..<='Z' | '_' | '-' | '/' | '#' | '!') {
    None
  } else {
    Some(end)
  }
}

///|
fn markdown_bare_url(value : StringView) -> Bool {
  for scheme in ["https://", "http://", "mailto:"] {
    if value.length() < scheme.length() {
      continue
    }
    let matches = for index in 0..<scheme.length() {
      let actual = value[index].unsafe_to_char()
      if @cmark_char.to_ascii_lower(actual) != scheme[index].unsafe_to_char() {
        break false
      }
    } nobreak {
      true
    }
    if matches {
      return true
    }
  }
  false
}

///|
// Use cmark's source spans to distinguish literal reference markers from
// backslash escapes and entities. Let cmark decode the surrounding text.
fn render_markdown_references(
  ctx : @cmark_renderer.Context,
  text : @cmark.Node[String],
  source : String,
  repo : @domain.RepoId,
) -> Bool {
  guard text.v.contains("#") || text.v.contains("!") else { return false }
  let { first_ccode: first, last_ccode, .. } = text.meta.loc
  let end = last_ccode + 1
  guard first >= 0 && first < end && end <= source.length() else {
    return false
  }
  let decoded = StringBuilder()
  fn write_text(first, end) {
    if first < end {
      ctx.string(
        markdown_escape(
          @cmark_char.utf_16_clean_unesc_unref(
            decoded,
            source,
            first~,
            last=end - 1,
          ),
        ),
      )
    }
  }

  for pos = first, plain_start = first; pos < end; {
    match source[pos] {
      '#' | '!' => {
        let previous = @cmark_char.prev_char(source[:], first=0, before=pos)
        let boundary = previous.is_whitespace() ||
          !previous.is_ascii() ||
          "([{<\"',;:*".contains(previous.to_string()) ||
          (pos == first && (previous == '_' || previous == '>'))
        if boundary &&
          markdown_reference_length(source[pos:end]) is Some(length) {
          write_text(plain_start, pos)
          let kind = if source[pos] == '#' {
            "issues"
          } else {
            "merge-requests"
          }
          let number = source[pos + 1:pos + length].to_owned()
          let url = markdown_escape("\{repo_link(repo)}/\{kind}/\{number}")
          ctx.string(
            "<a href=\"\{url}\" rel=\"nofollow noreferrer\">\{source[pos:pos + length]}</a>",
          )
          continue pos + length, pos + length
        }
      }
      'h' | 'H' | 'm' | 'M' if markdown_bare_url(source[pos:end]) => {
        let mut next = pos
        for ch in source[pos:end] {
          if ch.is_whitespace() {
            break
          }
          next += ch.to_string().length()
        }
        continue next, plain_start
      }
      _ => ()
    }
    continue pos + 1, plain_start
  } nobreak {
    if plain_start == first {
      false
    } else {
      write_text(plain_start, end)
      true
    }
  }
}

///|
fn write_markdown_title(
  ctx : @cmark_renderer.Context,
  title : @cmark.Seq[@cmark.Tight]?,
) -> Unit {
  if title is Some(lines) {
    let title = markdown_escape(
      lines.iter().map(line => line.node.v).join("\n"),
    )
    ctx.string(" title=\"\{title}\"")
  }
}

///|
fn render_markdown_link(
  ctx : @cmark_renderer.Context,
  label : @cmark.Inline,
  url : String,
  title : @cmark.Seq[@cmark.Tight]?,
  in_link_label : Ref[Bool],
) -> Unit raise {
  let was_in_link_label = in_link_label.val
  let linked = !was_in_link_label && markdown_link(url)
  if linked {
    ctx.string(
      "<a href=\"\{markdown_escape(url)}\" rel=\"nofollow noreferrer\"",
    )
    write_markdown_title(ctx, title)
    ctx.char('>')
  }
  in_link_label.val = true
  ctx.inline(label)
  in_link_label.val = was_in_link_label
  if linked {
    ctx.string("</a>")
  }
}

///|
fn markdown_raw_inline(html : @cmark.InlineRawHtml) -> String {
  html.0.iter().map(line => line.node.v).join("\n")
}

///|
fn render_markdown_image(
  ctx : @cmark_renderer.Context,
  image : @cmark.InlineLink,
  file_context : MarkdownFileContext?,
  in_link_label : Bool,
) -> Unit {
  // Preserve literal angle-bracket text in attachment filenames and labels.
  let label = @cmark.Mapper::new(inline=fn(_, inline) {
      match inline {
        RawHtml({ v: html, meta, }) =>
          Map(Some(Text({ v: markdown_raw_inline(html), meta, })))
        _ => Default
      }
    })
    .map_inline(image.text)
    .unwrap_or(image.text)
  let alt_plain = label
    .to_plain_text(break_on_soft=false)
    .iter()
    .map(line => line.iter().join(""))
    .join("\n")
  guard image.reference_definition(ctx.doc.defs)
    is Some(LinkDef({ v: { dest: Some({ v: url, .. }), title, .. }, .. })) &&
    resolve_markdown_image_url(url, file_context) is Some(resolved_url) else {
    ctx.string(markdown_escape(alt_plain))
    return
  }
  let title_plain = title.map(lines => {
    lines.iter().map(line => line.node.v).join("\n")
  })
  write_safe_img(
    ctx,
    resolved_url,
    alt_plain,
    title_plain,
    None,
    None,
    in_link_label,
  )
}

///|
fn markdown_html(
  source : String,
  repo~ : @domain.RepoId? = None,
  file_context~ : MarkdownFileContext? = None,
) -> String raise {
  let doc = @cmark.Doc::from_string(source, locs=repo is Some(_), strict=false)
  let in_link_label = Ref(false)
  let renderer = @cmark_renderer.Renderer::new(
    inline=fn(ctx, inline) raise {
      match inline {
        Text(text) if !in_link_label.val && repo is Some(repo) =>
          return render_markdown_references(ctx, text, source, repo)
        Link({ v: link, .. }) =>
          match link.reference_definition(ctx.doc.defs) {
            Some(LinkDef({ v: def, .. })) =>
              render_markdown_link(
                ctx,
                link.text,
                def.dest.map(node => node.v).unwrap_or(""),
                def.title,
                in_link_label,
              )
            _ => return false
          }
        Autolink({ v: { is_email, link, }, .. }) => {
          let url = if is_email { "mailto:" + link.v } else { link.v }
          render_markdown_link(ctx, Text(link), url, None, in_link_label)
        }
        Image({ v: image, .. }) =>
          render_markdown_image(ctx, image, file_context, in_link_label.val)
        RawHtml({ v: html, .. }) => {
          let raw = markdown_raw_inline(html)
          if !render_html_img(ctx, raw, file_context, in_link_label.val) {
            ctx.string(markdown_escape(raw))
          }
        }
        _ => return false
      }
      true
    },
    block=fn(ctx, block) raise {
      match block {
        // The page title owns h1.
        Heading({ v: { level, inline, .. }, .. }) => {
          let level = Int32::min(level + 1, 6)
          ctx.string("<h\{level}>")
          ctx.inline(inline)
          ctx.string("</h\{level}>\n")
        }
        HtmlBlock({ v: HtmlBlock(lines), .. }) => {
          let raw = lines.iter().map(line => line.v).join("\n")
          if parse_html_img_tag(raw) is Some(_) {
            ctx.string("<p>")
            ignore(render_html_img(ctx, raw, file_context, false))
            ctx.string("</p>\n")
          } else {
            ctx.string("<p>\{markdown_escape(raw)}</p>\n")
          }
        }
        _ => return false
      }
      true
    },
  )
  @cmark_html.renderer(safe=true).compose(renderer).doc_to_string(doc)
}

///|
pub fn markdown(
  value : String,
  repo~ : @domain.RepoId? = None,
  file_context~ : MarkdownFileContext? = None,
) -> @moonback.Html {
  let html = markdown_html(value, repo~, file_context~) catch {
    _ => return @moonback.Html::escape(value)
  }
  @moonback.Html::raw(html)
}

///|
/// Link local references without interpreting commit messages as Markdown.
pub fn commit_message(
  repo : @domain.RepoId,
  message : String,
) -> @moonback.Html {
  Html(b => {
    for pos = 0, start = 0; pos < message.length(); {
      if message[pos] is ('#' | '!') &&
        (
          pos == 0 ||
          message[pos - 1] is (' ' | '\n' | '\t' | '(' | '[' | ',' | ':')
        ) &&
        markdown_reference_length(message[pos:]) is Some(length) {
        let kind = if message[pos] == '#' { "issues" } else { "merge-requests" }
        let number = message[pos + 1:pos + length].to_owned()
        b <+
          "\{message[start:pos].to_owned()}<a href=\"\{repo_link(repo)}/\{kind}/\{number}\">\{message[pos:pos + length].to_owned()}</a>"
        continue pos + length, pos + length
      }
      continue pos + 1, start
    } nobreak {
      b <+ "\{message[start:].to_owned()}"
    }
  })
}
