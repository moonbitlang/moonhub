///|
let valid_1x1_png : Bytes = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\rIDATx\x9cc`\x00\x00\x00\x02\x00\x01H\xaf\xa4q\x00\x00\x00\x00IEND\xaeB`\x82"

///|
// Valid PNG signature + IHDR declaring 9000x9000 (exceeds 8192 dimension bound).
let bomb_png : Bytes = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x23\x28\x00\x00\x23\x28\x08\x06\x00\x00\x00\x00\x00\x00\x00"

///|
let valid_badge_svg : Bytes = b"<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" width=\"88\" height=\"20\" role=\"img\" aria-label=\"build: passing\"><title>build: passing</title><linearGradient id=\"s\" x2=\"0\" y2=\"100%\"><stop offset=\"0\" stop-color=\"#bbb\" stop-opacity=\".1\"/><stop offset=\"1\" stop-opacity=\".1\"/></linearGradient><clipPath id=\"r\"><rect width=\"88\" height=\"20\" rx=\"3\" fill=\"#fff\"/></clipPath><g clip-path=\"url(#r)\"><rect width=\"37\" height=\"20\" fill=\"#555\"/><rect x=\"37\" width=\"51\" height=\"20\" fill=\"#4c1\"/><rect width=\"88\" height=\"20\" fill=\"url(#s)\"/></g><g fill=\"#fff\" text-anchor=\"middle\"><text x=\"19\" y=\"14\">build</text><text x=\"62\" y=\"14\">passing</text></g></svg>"

///|
test "external image content verification validates magic bytes, raster dimensions, and safe SVG" {
  assert_true(
    verify_external_image_bytes(valid_1x1_png) is Some(Raster("image/png", _)),
  )
  assert_true(verify_external_image_bytes(bomb_png) is None)
  assert_true(verify_external_image_bytes(valid_badge_svg) is Some(Svg(_)))
  for
    bad in [
      b"<html><script>alert(1)</script></html>", b"<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>",
      b"<svg xmlns=\"http://www.w3.org/2000/svg\" onload=\"alert(1)\"></svg>", b"<svg xmlns=\"http://www.w3.org/2000/svg\"><foreignObject><body>hi</body></foreignObject></svg>",
      b"<!DOCTYPE svg [<!ENTITY xxe SYSTEM \"file:///etc/passwd\">]><svg>&xxe;</svg>",
      b"<svg xmlns=\"http://www.w3.org/2000/svg\"><image href=\"https://tracker.example/pixel.png\"/></svg>",
      b"<svg xmlns=\"http://www.w3.org/2000/svg\"><style>rect{fill:url(https://tracker.example/a)}</style><rect/></svg>",
      b"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"9999\" height=\"20\"><rect/></svg>",
    ] {
    assert_true(verify_external_image_bytes(bad) is None)
  }
}

///|
async test "external image proxy serves PNG and SVG badges without leaking viewer headers and blocks SSRF and active content" {
  let received_headers : Ref[Array[String]] = Ref([])
  @async.with_task_group(group => {
    // 1. Start mock upstream image server on 127.0.0.1.
    let upstream = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
    defer upstream.close()
    let upstream_port = upstream.addr.port()
    let upstream_origin = "http://127.0.0.1:\{upstream_port}"
    group.spawn_bg(no_wait=true, allow_failure=true, () => {
      for ;; {
        let (conn, _) = upstream.accept()
        group.spawn_bg(no_wait=true, allow_failure=true, () => {
          defer conn.close()
          let req_buf : Array[Byte] = []
          let mut header_end = -1
          while header_end < 0 {
            match conn.read_some(max_len=4096) {
              Some(chunk) if !chunk.is_empty() => {
                req_buf.append(chunk.to_array())
                let mut i = 0
                while i + 3 < req_buf.length() {
                  if req_buf[i] == b'\r' &&
                    req_buf[i + 1] == b'\n' &&
                    req_buf[i + 2] == b'\r' &&
                    req_buf[i + 3] == b'\n' {
                    header_end = i
                    break
                  }
                  i += 1
                }
              }
              _ => return
            }
          }
          let req_text = @utf8.decode(
            Bytes::from_array(req_buf[:header_end].to_owned()),
          )
          received_headers.val.push(req_text)
          let first_line = req_text.split("\r\n").next().unwrap_or("")
          let path = first_line
            .split(" ")
            .collect()
            .get(1)
            .unwrap_or("/")
            .to_owned()
          if path == "/shot.png" {
            conn.write(
              "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \{valid_1x1_png.length()}\r\nConnection: close\r\n\r\n",
            )
            conn.write(valid_1x1_png)
          } else if path == "/badge/C++?style=flat" {
            conn.write(
              "HTTP/1.1 200 OK\r\nContent-Type: image/svg+xml\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",
            )
            let hex_len = valid_badge_svg.length().to_string(radix=16)
            conn.write("\{hex_len}\r\n")
            conn.write(valid_badge_svg)
            conn.write("\r\n0\r\n\r\n")
          } else if path == "/redirect-ok" {
            conn.write(
              "HTTP/1.1 302 Found\r\nLocation: /shot.png\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
          } else if path == "/redirect-ssrf" {
            conn.write(
              "HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/latest/meta-data/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
          } else if path == "/redirect-loop" {
            conn.write(
              "HTTP/1.1 302 Found\r\nLocation: /redirect-loop\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
          } else if path == "/fake.png" {
            let html = b"<html><script>alert(1)</script></html>"
            conn.write(
              "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: \{html.length()}\r\nConnection: close\r\n\r\n",
            )
            conn.write(html)
          } else if path == "/bad.svg" {
            let svg = b"<svg xmlns=\"http://www.w3.org/2000/svg\" onload=\"alert(1)\"></svg>"
            conn.write(
              "HTTP/1.1 200 OK\r\nContent-Type: image/svg+xml\r\nContent-Length: \{svg.length()}\r\nConnection: close\r\n\r\n",
            )
            conn.write(svg)
          } else if path == "/bomb.png" {
            conn.write(
              "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: \{bomb_png.length()}\r\nConnection: close\r\n\r\n",
            )
            conn.write(bomb_png)
          } else {
            conn.write(
              "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
          }
        })
      }
    })

    // 2. Start minimal Moonback server with the external image proxy route.
    let proxy_module : @moonback.Module = Module(ctx => {
      ctx.get("/-/external-image", handle_external_image_proxy)
    })
    let app = @moonback.App(proxy_module)
    defer app.close()
    let listener = @moonback.listen(host="127.0.0.1", port=0)
    let proxy_port = listener.addr.port()
    group.spawn_bg(no_wait=true, allow_failure=true, () => app.serve(listener))

    @web_ui.set_external_image_allowed_origins_for_test(Some([upstream_origin]))
    defer @web_ui.set_external_image_allowed_origins_for_test(None)

    // 3. Valid PNG screenshot (even when upstream lies with Content-Type: text/plain).
    let png_proxy = @web_ui.resolve_external_image_url(
      "\{upstream_origin}/shot.png",
    ).unwrap()
    let (res_png, body_png) = @http.get(
      "http://127.0.0.1:\{proxy_port}\{png_proxy}",
      headers={
        "Cookie": "moonhub_session=super-secret-cookie",
        "Authorization": "Bearer secret-token",
        "Referer": "https://moonhub.example/alice/private-repo",
      },
    )
    assert_eq(res_png.code, 200)
    assert_eq(res_png.headers.get("content-type"), Some("image/png"))
    assert_eq(res_png.headers.get("x-content-type-options"), Some("nosniff"))
    assert_eq(res_png.headers.get("referrer-policy"), Some("no-referrer"))
    assert_eq(
      res_png.headers.get("content-security-policy"),
      Some("default-src 'none'; sandbox"),
    )
    assert_eq(body_png.binary(), valid_1x1_png)

    // Verify viewer cookies, Authorization, and private repo Referer were NEVER forwarded upstream.
    let last_upstream = received_headers.val[received_headers.val.length() - 1]
    assert_false(last_upstream.to_lower().contains("cookie:"))
    assert_false(last_upstream.to_lower().contains("authorization:"))
    assert_false(last_upstream.to_lower().contains("referer:"))
    assert_false(last_upstream.contains("private-repo"))

    // 4. Chunked SVG badge with '+' and query string: inline for Sec-Fetch-Dest: image,
    // attachment for top-level navigation.
    let svg_proxy = @web_ui.resolve_external_image_url(
      "\{upstream_origin}/badge/C++?style=flat",
    ).unwrap()
    let (res_svg_img, body_svg_img) = @http.get(
      "http://127.0.0.1:\{proxy_port}\{svg_proxy}",
      headers={ "Sec-Fetch-Dest": "image" },
    )
    assert_eq(res_svg_img.code, 200)
    assert_eq(
      res_svg_img.headers.get("content-type"),
      Some("image/svg+xml; charset=utf-8"),
    )
    assert_true(
      res_svg_img.headers
      .get("content-security-policy")
      .unwrap_or("")
      .contains("sandbox"),
    )
    assert_eq(res_svg_img.headers.get("content-disposition"), None)
    assert_eq(body_svg_img.binary(), valid_badge_svg)

    let (res_svg_doc, _) = @http.get(
      "http://127.0.0.1:\{proxy_port}\{svg_proxy}",
      headers={ "Sec-Fetch-Dest": "document" },
    )
    assert_eq(res_svg_doc.code, 200)
    assert_eq(
      res_svg_doc.headers.get("content-disposition"),
      Some("attachment; filename=\"badge.svg\""),
    )

    // 5. Redirect within allowed origin succeeds; SSRF redirect and redirect loop are blocked.
    let redir_ok = @web_ui.resolve_external_image_url(
      "\{upstream_origin}/redirect-ok",
    ).unwrap()
    let (res_redir_ok, body_redir_ok) = @http.get(
      "http://127.0.0.1:\{proxy_port}\{redir_ok}",
    )
    assert_eq(res_redir_ok.code, 200)
    assert_eq(body_redir_ok.binary(), valid_1x1_png)

    let redir_ssrf = @web_ui.resolve_external_image_url(
      "\{upstream_origin}/redirect-ssrf",
    ).unwrap()
    let (res_ssrf, _) = @http.get("http://127.0.0.1:\{proxy_port}\{redir_ssrf}")
    assert_eq(res_ssrf.code, 403)

    let redir_loop = @web_ui.resolve_external_image_url(
      "\{upstream_origin}/redirect-loop",
    ).unwrap()
    let (res_loop, _) = @http.get("http://127.0.0.1:\{proxy_port}\{redir_loop}")
    assert_eq(res_loop.code, 502)

    // 6. Fake PNG HTML, active SVG, and PNG dimension bomb are rejected with 415.
    for path in ["/fake.png", "/bad.svg", "/bomb.png"] {
      let url = @web_ui.resolve_external_image_url("\{upstream_origin}\{path}").unwrap()
      let (res, _) = @http.get("http://127.0.0.1:\{proxy_port}\{url}")
      assert_eq(res.code, 415)
    }

    // 7. Missing/forged HMAC signature rejected with 403; upstream 404 returns 502.
    let (res_forged, _) = @http.get(
      "http://127.0.0.1:\{proxy_port}/-/external-image?url=https%3A%2F%2Fexample.com%2Fa.png&sig=" +
      "0".repeat(64),
    )
    assert_eq(res_forged.code, 403)
    let missing_url = @web_ui.resolve_external_image_url(
      "\{upstream_origin}/missing.png",
    ).unwrap()
    let (res_missing, _) = @http.get(
      "http://127.0.0.1:\{proxy_port}\{missing_url}",
    )
    assert_eq(res_missing.code, 502)
  })
}
