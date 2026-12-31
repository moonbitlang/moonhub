///|
async test "anonymous homepage sets data-ui-enhanced before first paint to prevent filter-bar CLS" {
  @page_test.with_test_app(index_module, (port, pool, _) => {
    let (response, html) = @http_test.http_get_path(port, "/")
    assert_eq(response.code, 200)
    assert_true(
      html.contains(
        "id=\"sidebar-preference\">document.documentElement.dataset.uiEnhanced='true';try{if(false&&localStorage.getItem('moonhub.sidebar')==='collapsed')",
      ),
      msg=html,
    )
    assert_true(html.contains("data-filter-control"), msg=html)
    assert_true(html.contains(">1 repository</span>"))
    assert_true(
      html.contains(
        "document.documentElement.dataset.fileToolbarReserved='true'",
      ),
      msg=html,
    )
    assert_true(
      html.contains(
        "onerror=\"document.documentElement.removeAttribute(&#39;data-ui-enhanced&#39;);document.documentElement.removeAttribute(&#39;data-sidebar-collapsed&#39;)\"",
      ),
      msg=html,
    )
    ignore(@db_test.make_repository_public(pool))
    let (plural_res, plural_html) = @http_test.http_get_path(port, "/")
    assert_eq(plural_res.code, 200)
    assert_true(plural_html.contains(">2 repositories</span>"))
  })
}
