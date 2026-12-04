--- Collects tweets and media from a Twitter/X archive for a given date range into a single markdown
--- file. Skips replies to other accounts, but keeps self-replies (threads).
---
--- Usage:
---   nvim -l twitter-to-md.lua <archive.zip> <from_date> <to_date> <output.md>
---
--- Examples:
---   nvim -l twitter-to-md.lua twitter-archive.zip 2025-01-01 2025-12-31 output.md
---   nvim -l twitter-to-md.lua twitter-archive.zip 2025-01-01 2025-12-31 ~/dev/site/content/post/2025-12-31-tweets.md
---
--- Extracts the .zip into a sibling directory, or reuses that directory if it exists.
--- Copies archived media to a `media-<name>/` directory (see `media_location`).

-- Archive dates are UTC, so make os.time() and os.date() use UTC.
vim.env.TZ = 'UTC'

local months = {
  Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6,
  Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12,
}

--- Parses a tweet date ("Fri Apr 24 19:25:17 +0000 2026") or ISO date ("2026-04-24T19:25:17.000Z").
--- @param s string
--- @return integer
local function parse_date(s)
  local y, mo, d, h, mi, sec = s:match('^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)')
  if not y then
    local mon
    mon, d, h, mi, sec, y = s:match('^%a+ (%a+) (%d+) (%d+):(%d+):(%d+) %+0000 (%d+)$')
    mo = months[mon]
  end
  assert(mo, ('invalid date: %s'):format(s))
  return os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = sec })
end

--- Reads all parts of an archive data file (e.g. "tweets.js", "tweets-part1.js"), which look like
--- `window.YTD.tweets.part0 = [...]`.
--- @param archive string
--- @param name string e.g. "tweets"
--- @return table[]
local function read_data(archive, name)
  local items = {}
  for _, f in ipairs(vim.fn.glob(('%s/data/%s*.js'):format(archive, name), false, true)) do
    local json = vim.fn.readblob(f):gsub('^[^=]*=', '', 1)
    vim.list_extend(items, vim.json.decode(json))
  end
  return items
end

--- Replaces each `u[from]` in `text` with `u[to]`, e.g. t.co URLs with their expanded URLs.
--- @param text string
--- @param urls table[]?
--- @param from string
--- @param to string
--- @return string
local function expand_urls(text, urls, from, to)
  for _, u in ipairs(urls or {}) do
    text = text:gsub(vim.pesc(u[from]), function()
      return u[to]
    end)
  end
  return text
end

--- Decides where to copy media for `output` ("foo.md"), and the URL prefix that links it:
--- - In a Hugo site's `content/`: `<site>/static/media-foo/`, linked as `/media-foo` (Hugo serves
---   `static/` at the site root, so this works regardless of permalink "depth").
--- - Else: `media-foo/` next to `output`, linked as `./media-foo`.
--- @param output string
--- @return { dir: string, url: string }
local function media_location(output)
  output = vim.fs.abspath(output)
  local name = ('media-%s'):format(vim.fn.fnamemodify(output, ':t:r'))
  local site = vim.fs.root(output, { 'hugo.toml', 'hugo.yaml', 'hugo.json' })
  if site and vim.fs.relpath(vim.fs.joinpath(site, 'content'), output) then
    return { dir = vim.fs.joinpath(site, 'static', name), url = ('/%s'):format(name) }
  end
  return { dir = vim.fs.joinpath(vim.fs.dirname(output), name), url = ('./%s'):format(name) }
end

--- Lists a tweet's media: archived files named "{tweet_id}-*" (copied to `media.dir`), else remote
--- URLs.
--- @param archive string
--- @param tw table
--- @param media { dir: string, url: string } (see `media_location`)
--- @return string[]
local function media_lines(archive, tw, media)
  local files = vim.fn.glob(('%s/data/tweets_media/%s-*'):format(archive, tw.id_str), false, true)
  if #files > 0 then
    vim.fn.mkdir(media.dir, 'p')
    return vim.tbl_map(function(f)
      local name = vim.fs.basename(f)
      assert(vim.uv.fs_copyfile(f, vim.fs.joinpath(media.dir, name)))
      local ref = ('%s/%s'):format(media.url, name)
      return vim.fs.ext(f) == 'mp4' and ('Video: [%s](%s)'):format(name, ref)
        or ('![media](%s)'):format(ref)
    end, files)
  end
  local lines = {}
  for _, m in ipairs(tw.extended_entities and tw.extended_entities.media or {}) do
    if m.type == 'photo' then
      table.insert(lines, ('![media](%s)'):format(m.media_url_https))
    else -- "video" or "animated_gif"
      local v = vim.iter(m.video_info.variants):find(function(v)
        return v.content_type == 'video/mp4'
      end)
      if v then
        table.insert(lines, ('Video: [link](%s)'):format(v.url))
      end
    end
  end
  return lines
end

--- Formats a tweet as markdown lines.
--- @param tw table
--- @param note table? Long-form ("note tweet") text, which `tw.full_text` truncates.
--- @param archive string
--- @param media { dir: string, url: string } (see `media_location`)
--- @return string[]
local function format_tweet(tw, note, archive, media)
  local text = note and expand_urls(note.text, note.urls, 'shortUrl', 'expandedUrl')
    or expand_urls(tw.full_text, tw.entities.urls, 'url', 'expanded_url')
  -- Media is listed below the text.
  for _, m in ipairs(tw.entities.media or {}) do
    text = text:gsub('%s*' .. vim.pesc(m.url), '')
  end
  local lines = { os.date('### %Y-%m-%d %H:%M UTC', tw.ts), '', (text:gsub('%s+$', '')), '' }
  local media_md = media_lines(archive, tw, media)
  if #media_md > 0 then
    vim.list_extend(lines, media_md)
    table.insert(lines, '')
  end
  vim.list_extend(lines, {
    ('> Tweet ID: %s | Likes: %s | Retweets: %s'):format(
      tw.id_str,
      tw.favorite_count,
      tw.retweet_count
    ),
    '',
    '---',
    '',
  })
  return lines
end

--- @param zip string Twitter archive .zip file
--- @param from_date string Start date (inclusive), YYYY-MM-DD
--- @param to_date string End date (inclusive), YYYY-MM-DD
--- @param output string Output markdown file
local function main(zip, from_date, to_date, output)
  local archive = vim.fs.abspath(zip):gsub('%.zip$', '')
  if vim.fn.isdirectory(archive) == 0 then
    print(('Extracting %s -> %s'):format(zip, archive))
    local r = vim.system({ 'unzip', '-q', zip, '-d', archive }):wait()
    assert(r.code == 0, r.stderr)
  end

  local tweets = vim.tbl_map(function(item)
    item.tweet.ts = parse_date(item.tweet.created_at)
    return item.tweet
  end, read_data(archive, 'tweets'))
  assert(#tweets > 0, ('No tweets in %s/data. Is this a Twitter archive?'):format(archive))
  local by_id, by_ts = {}, {}
  for _, tw in ipairs(tweets) do
    by_id[tw.id_str] = tw
    by_ts[tw.ts] = tw
  end

  local notes = {} -- Tweet id => note-tweet `core` (text, urls).
  for _, item in ipairs(read_data(archive, 'note-tweet')) do
    local ts = parse_date(item.noteTweet.createdAt)
    -- A note may be created 1s before its tweet.
    local tw = by_ts[ts] or by_ts[ts + 1]
    if tw then
      notes[tw.id_str] = item.noteTweet.core
    end
  end

  local from = parse_date(from_date .. 'T00:00:00')
  local to = parse_date(to_date .. 'T00:00:00') + 86400
  local selected = vim.tbl_filter(function(tw)
    local reply_to_other = tw.in_reply_to_status_id_str and not by_id[tw.in_reply_to_status_id_str]
    return tw.ts >= from and tw.ts < to and not reply_to_other and not tw.full_text:match('^@')
  end, tweets)
  table.sort(selected, function(a, b)
    return a.ts < b.ts
  end)
  print(('Selected %d of %d tweets'):format(#selected, #tweets))

  -- Front matter for Hugo. Date is today, not `to_date`: Hugo skips future-dated posts.
  local lines = {
    '---',
    ("title: 'Tweets: %s to %s'"):format(from_date, to_date),
    ('date: %s'):format(os.date('%Y-%m-%d')),
    '---',
    '',
    ('Total: %d tweets'):format(#selected),
    '',
    '---',
    '',
  }
  local media = media_location(output)
  for _, tw in ipairs(selected) do
    vim.list_extend(lines, format_tweet(tw, notes[tw.id_str], archive, media))
  end
  vim.fn.writefile(table.concat(lines, '\n'), output)
  print(('Wrote %s'):format(output))
end

if #arg ~= 4 then
  print(('Usage: nvim -l %s <archive.zip> <from_date> <to_date> <output.md>'):format(arg[0]))
  print('  from_date, to_date: inclusive, YYYY-MM-DD')
  os.exit(1)
end
main(unpack(arg))
