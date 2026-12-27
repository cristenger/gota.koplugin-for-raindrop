-- Receive the implementation loaded before the UI fixtures replaced modules.
return function(test, equal, truthy, contains, API, ContentProcessor, UIBuilder, Dialogs)
    local domain = require("gota_raindrop")
    local builder = UIBuilder:new()
    local processor = ContentProcessor:new()
    local function apiWith(response)
        local api = API:new({ getToken = function() return "synthetic" end })
        function api:makeRequest() return response end
        return api
    end

    test("advanced search counts effective criteria and supports exclusions without a term", function()
        equal(domain.searchFilters({tag = " # ", match="any"}), nil)
        local filters = domain.searchFilters({type = " Link ", match="any"})
        equal(filters.type, "link")
        equal(filters.match_or, nil)
        filters = domain.searchFilters({match="any", quick={file=true}, more={
            exclude_tag = "-#ensayo", exclude_type = "IMAGE", created = " >2024-02-29 ",
        }})
        equal(filters.exclude_tag, "ensayo")
        equal(filters.exclude_type, "image")
        equal(filters.created, ">2024-02-29")
        truthy(filters.match_or and filters.file)
    end)

    test("bad filter values fail at the form and request boundaries without throwing", function()
        local api = apiWith({items={}})
        for _, fields in ipairs({{created="2025-02-29"}, {last_update="<2024-04-31"},
            {type="unknown"}, {exclude_type="other"}}) do
            local value, err = api:searchRaindrops("", 0, 25, fields)
            truthy(not value and type(err) == "string")
            equal(domain.searchFilters({more=fields}), nil)
        end
        equal(api.cache_entry_count, 0)
    end)

    test("plain article keeps paragraph and list structure without duplicating its heading", function()
        local article = {title="Crónica", cache={text="<article><h1>Crónica</h1><p>東京</p>" ..
            "<p>عربي</p><ul><li>Uno<ul><li>Dos</li></ul></li></ul><p>Fin</p></article>"}}
        equal(processor:formatArticleText(article), "Crónica\n\n東京\n\nعربي\n\n• Uno\n  • Dos\n\nFin")
        article.cache.text = "<article><script>skip()</script><p> </p></article>"
        equal(processor:formatArticleText(article), nil)
    end)

    test("marker substitution preserves code whitespace and literal percentages at scale", function()
        local code = "  100% &amp; %1  "
        local text = processor:htmlToText(string.rep("<code>" .. code .. "</code>", 2500))
        equal(text, string.rep("  100% & %1  ", 2500))
    end)

    test("list envelopes reject sparse and malformed data and evict invalid responses", function()
        for _, response in ipairs({{items={n=1}}, {items={[2]={}}}, {items={true}},
            {items={}, count=-1}, {items={}, count="many"}, {items={}, count=2^53}}) do
            local api = apiWith(response)
            local result, err = api:searchRaindrops("private-query", 0, 25)
            truthy(not result and err and not err:find("private-query", 1, true))
            equal(next(api.response_cache), nil)
            equal(api.cache_entry_count, 0)
        end
    end)

    test("facet validation rejects malformed ids and counts before the picker", function()
        for _, response in ipairs({{tags={false}}, {types={{_id=3}}}, {tags={{_id="t",count=-1}}}}) do
            local api = apiWith(response)
            local result, err = api:getFilters(0)
            truthy(not result and err)
            equal(api.cache_entry_count, 0)
        end
        truthy(apiWith({tags={{_id="tag",count=10}}}):getFilters(0))
    end)

    test("request debug output contains the resource without search criteria", function()
        local logger = require("logger")
        local previous, lines = logger.dbg, {}
        logger.dbg = function(...) lines[#lines+1] = table.concat({...}, " ") end
        local api = API:new({ getToken = function() return "synthetic" end })
        function api:_performRequest() return '{"ok":true}', nil, 200, {} end
        local ok, response = pcall(api.makeRequest, api, "/raindrops/0?search=private-query")
        logger.dbg = previous
        truthy(ok and response and response.ok)
        local log = table.concat(lines)
        contains(log, "/raindrops/0")
        equal(log:find("private-query", 1, true), nil)
    end)
end
