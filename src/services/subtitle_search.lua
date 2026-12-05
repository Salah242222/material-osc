-- searches SubSource for subtitles to the playing video, then downloads the
-- chosen one into the video's subtitle folder (the cache for streams) and
-- loads it
local subtitle_search = {}

local API = "https://api.subsource.net/api/v1"
local USER_AGENT = "material-osc"
local SUBTITLE_TYPES = {srt = true, ass = true, ssa = true, vtt = true}
local VIDEO_TYPES = {mkv = true, mp4 = true, avi = true, m4v = true, mov = true,
  webm = true, ts = true, m2ts = true, wmv = true, flv = true, mpg = true}

-- SubSource's name for each language, then the codes it may be given as
-- (mpv's slang or subtitle_search_languages); the first code names files
local LANGUAGES = {
  {"arabic", "ar", "ara"}, {"english", "en", "eng"},
  {"french", "fr", "fre", "fra"}, {"spanish", "es", "spa"},
  {"german", "de", "ger", "deu"}, {"italian", "it", "ita"},
  {"portuguese", "pt", "por"}, {"brazilian_portuguese", "pb", "pob", "pt-br"},
  {"russian", "ru", "rus"}, {"turkish", "tr", "tur"},
  {"farsi_persian", "fa", "per", "fas"}, {"indonesian", "id", "ind"},
  {"malay", "ms", "may", "msa"}, {"dutch", "nl", "dut", "nld"},
  {"polish", "pl", "pol"}, {"swedish", "sv", "swe"}, {"danish", "da", "dan"},
  {"norwegian", "no", "nor", "nob"}, {"finnish", "fi", "fin"},
  {"greek", "el", "gre", "ell"}, {"hebrew", "he", "heb"},
  {"hindi", "hi", "hin"}, {"urdu", "ur", "urd"}, {"bengali", "bn", "ben"},
  {"korean", "ko", "kor"}, {"japanese", "ja", "jpn"},
  {"vietnamese", "vi", "vie"}, {"thai", "th", "tha"},
  {"czech", "cs", "cze", "ces"}, {"hungarian", "hu", "hun"},
  {"romanian", "ro", "rum", "ron"}, {"ukrainian", "uk", "ukr"},
  {"croatian", "hr", "hrv"}, {"serbian", "sr", "srp"},
  {"bulgarian", "bg", "bul"}, {"chinese_bg_code", "zh", "chi", "zho"}
}
local BY_CODE = {}
for _, language in ipairs(LANGUAGES) do
  for _, code in ipairs(language) do BY_CODE[code] = language end
end

-- the season and episode a name gives (S01E02, S01.E02, 1x02)
local function episode_in(name)
  local season, episode = tostring(name):match("[Ss](%d%d?)[%._ %-]?[Ee](%d%d?%d?)")
  if not season then
    season, episode = tostring(name):match("%f[%d](%d%d?)[xX](%d%d%d?)%f[%D]")
  end
  return tonumber(season), tonumber(episode)
end

local function same_episode(name, target)
  local season, episode = episode_in(name)
  return episode == target.episode and
    (not season or not target.season or season == target.season)
end

-- what to look for: GuessIt's parse when there is one, else the title cut
-- from a file name or typed text at its episode, year or quality
local function target_from(text, guess)
  guess = guess or {}
  local function first(value)
    return tonumber(type(value) == "table" and value[1] or value)
  end
  local season, episode = episode_in(text)
  local target = {
    title = guess.title, year = first(guess.year),
    season = first(guess.season) or season,
    episode = first(guess.episode) or episode
  }
  if not target.title then
    local plain = tostring(text):gsub("[%._]", " ")
    -- a year after the title's first word (1900-2099, not 1080 of 1080p)
    local year_at, year
    for at, digits in plain:gmatch("()%f[%d](%d%d%d%d)%f[%D]") do
      local value = tonumber(digits)
      if at > 1 and value >= 1900 and value <= 2099 then
        year_at, year = at, value
        break
      end
    end
    local markers = {(plain:find("%f[%w][Ss]%d%d?%s?[Ee]%d")),
      (plain:find("%f[%d]%d%d?[xX]%d%d")), year_at,
      (plain:lower():find("%f[%w]%d%d%d%d?p%f[%W]"))}
    local cut
    for index = 1, 4 do
      local at = markers[index]
      if at and at > 1 and (not cut or at < cut) then cut = at end
    end
    target.title = (cut and plain:sub(1, cut - 1) or plain)
      :gsub("%s+", " "):match("^%s*(.-)%s*$")
    target.year = target.year or year
  end
  target.query = target.title .. (target.episode and
    string.format(" S%02dE%02d", target.season or 1, target.episode) or
    (target.year and (" " .. target.year) or ""))
  return target
end

local function words(text)
  local found = {}
  for word in tostring(text):lower():gmatch("%w+") do
    if #word > 1 then found[word] = true end
  end
  return found
end

local function thousands(count)
  local text = tostring(math.floor(tonumber(count) or 0))
  return (text:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
end

function subtitle_search.new(args)
  local mp, utils, http, filesystem = args.mp, args.utils, args.http, args.filesystem
  local opts, toast, render = args.opts, args.toast, args.render
  local input = require "mp.input"
  local state = args.state
  local service = {}
  local operation, target, request_id = nil, nil, 0
  -- online videos' downloads in the cache, deleted when the player closes
  local cached_downloads = {}

  local function headers(accept)
    local key = tostring(opts.subsource_api_key or ""):match("^%s*(.-)%s*$")
    return {"X-API-Key: " .. key, "Accept: " .. accept}
  end

  -- why a SubSource reply failed (data: its JSON, if any), or nil
  local function problem(ok, response, data)
    local status = tonumber(response.status) or 0
    if not ok then return "SubSource can't be reached" end
    if status == 401 or status == 403 then return "SubSource rejected the API key" end
    if status == 429 then
      return "SubSource's request limit was reached, try again later"
    end
    if status < 200 or status >= 300 or (type(data) == "table" and data.success == false) then
      return type(data) == "table" and data.message or
        ("SubSource error (HTTP " .. status .. ")")
    end
  end

  -- a GET to SubSource; callback(data) on success, else (nil, message)
  local function api(path, query, callback)
    operation = http:get(API .. path, {
      headers = headers("application/json"), user_agent = USER_AGENT,
      form = query, connect_timeout = 10, max_time = 30
    }, function(ok, response)
      local data = ok and utils.parse_json(response.body or "") or nil
      local message = problem(ok, response, data) or
        (type(data) ~= "table" and "SubSource sent an unexpected reply")
      if message then return callback(nil, message) end
      callback(data.data or data)
    end)
  end

  local function languages()
    local source = tostring(opts.subtitle_search_languages or "")
    if not source:match("%S") then
      source = table.concat(mp.get_property_native("slang") or {}, ",")
    end
    local found, seen = {}, {}
    for code in source:lower():gmatch("[^,%s]+") do
      local language = BY_CODE[code]
      if language and not seen[language] then
        seen[language] = true
        found[#found + 1] = language
      end
    end
    if #found == 0 then found[1] = BY_CODE.en end
    return found
  end

  -- a show's seasons are separate entries: pick the season, or a movie by year
  local function pick_entry(entries)
    for _, entry in ipairs(entries) do
      local series = not tostring(entry.type or "movie"):lower():match("movie")
      local year = tonumber(entry.releaseYear or entry.year)
      if (target.season and series and tonumber(entry.season) == target.season) or
        (not target.season and target.year and not series and year and
          math.abs(year - target.year) <= 1) then
        return entry
      end
    end
    return entries[1]
  end

  local function result_rows(subtitles)
    local file_words = words(mp.get_property("filename", "") or "")
    local order = {}
    for index, language in ipairs(languages()) do order[language] = index end
    local rows = {}
    for _, subtitle in ipairs(subtitles) do
      local names = subtitle.releaseInfo or subtitle.releaseName or {}
      if type(names) ~= "table" then
        local lines = {}
        for line in tostring(names):gmatch("[^\r\n]+") do lines[#lines + 1] = line end
        names = lines
      end
      -- an episode keeps its own releases, season packs and unmarked ones
      local fits = not target.episode
      local marked = false
      for _, name in ipairs(names) do
        if select(2, episode_in(name)) then marked = true end
        if target.episode and same_episode(name, target) then fits = true end
      end
      if fits or not marked then
        local score = 0
        for word in pairs(words(names[1] or "")) do
          if file_words[word] then score = score + 1 end
        end
        local language = tostring(subtitle.language or "")
        local known = BY_CODE[language:lower():gsub("[^%w]+", "_")] or languages()[1]
        rows[#rows + 1] = {
          id = subtitle.subtitleId or subtitle.id,
          subtitle = true,
          label = names[1] or "Subtitle",
          details = language:gsub("_", " "):gsub("^%l", string.upper) ..
            " · " .. thousands(subtitle.downloads) .. " downloads" ..
            ((subtitle.hearingImpaired or subtitle.hi) and " · HI" or ""),
          code = known[2], rank = order[known] or 99,
          score = score, downloads = tonumber(subtitle.downloads) or 0
        }
      end
    end
    -- the first language first, then releases like the video's, then downloads
    table.sort(rows, function(a, b)
      if a.rank ~= b.rank then return a.rank < b.rank end
      if a.score ~= b.score then return a.score > b.score end
      return a.downloads > b.downloads
    end)
    return rows
  end

  local function finish(status, message, items)
    state.status, state.message, state.items = status, message, items or {}
    operation = nil
    render()
  end

  function service:available()
    return tostring(opts.subsource_api_key or ""):match("%S") ~= nil
  end

  -- searching or downloading: its spinners need frames
  function service:busy()
    return state.status == "searching" or state.loading_id ~= nil
  end

  -- searches for text, or what's playing when text is nil (keeping results
  -- already found for it, to spare the request limit)
  function service:search(text)
    local path = mp.get_property("path", "") or ""
    if not text and state.status == "done" and state.path == path then return end
    if operation then operation:cancel() end
    request_id = request_id + 1
    local id = request_id
    if text then target = target_from(text)
    else
      local name = mp.get_property("filename/no-ext", "") or ""
      if path:match("^%a[%w+.-]*://") then name = mp.get_property("media-title", name) end
      target = target_from(name, args.media_title:guess_for(path))
    end
    if target.title == "" then return self:edit_query() end
    state.query, state.path, state.loading_id = target.query, path, nil
    finish("searching")
    api("/movies/search", {searchType = "text", q = target.title}, function(entries, error)
      if id ~= request_id then return end
      local entry = entries and pick_entry(entries)
      if not entry then return finish(error and "error" or "done", error) end
      local slugs = {}
      for _, language in ipairs(languages()) do slugs[#slugs + 1] = language[1] end
      api("/subtitles", {movieId = entry.movieId or entry.id,
        language = table.concat(slugs, ","), limit = 100, sort = "popular"},
        function(subtitles, list_error)
          if id ~= request_id then return end
          if not subtitles then return finish("error", list_error) end
          finish("done", nil, result_rows(subtitles))
        end)
    end)
  end

  function service:edit_query()
    input.get({
      prompt = "Search SubSource:",
      default_text = state.query or "",
      submit = function(text) if text:match("%S") then self:search(text) end end,
      opened = function() args.set_input_active(true) end,
      closed = function() args.set_input_active(false) end
    })
  end

  -- the subtitle files in a folder and the folders in it
  local function subtitle_files(directory, found, depth)
    for _, name in ipairs(filesystem:list(directory, "files") or {}) do
      if SUBTITLE_TYPES[(name:match("%.(%w+)$") or ""):lower()] then
        local path = filesystem:join(directory, name)
        found[#found + 1] = {path = path, name = name,
          size = (filesystem:info(path) or {}).size or 0}
      end
    end
    if depth < 2 then
      for _, name in ipairs(filesystem:list(directory, "dirs") or {}) do
        subtitle_files(filesystem:join(directory, name), found, depth + 1)
      end
    end
    return found
  end

  -- the playing video's folder and name without extension; nil for streams
  local function video_folder()
    local path = mp.get_property("path", "") or ""
    if path:match("^%a[%w+.-]*://") or path == "-" then return nil end
    local directory, filename = filesystem:split(path)
    if not filename or filename == "" then return nil end
    if directory == "" then directory = mp.get_property("working-directory", ".") end
    return directory, (filename:gsub("%.[^.]+$", ""))
  end

  -- where subtitles go: the first of mpv's sub-file-paths (where mpv looks
  -- for them) in the video's folder, else the video's folder; for a stream,
  -- mpv's cache (cached is true)
  local function subtitle_folder()
    local directory = video_folder()
    if not directory then
      return mp.command_native({"expand-path", "~~/cache/material-osc/subtitles"}), true
    end
    local folder = (mp.get_property_native("sub-file-paths") or {})[1]
    return folder and filesystem:join(directory, folder) or directory, false
  end

  -- moves a subtitle into folder as <base>.<lang>.<ext>, or
  -- <base>.2.<lang>.<ext> and so on (mpv still reads the language), never
  -- over an existing file; the new path, or nil
  local function place(source, folder, code, base)
    local extension = source:match("%.(%w+)$") or "srt"
    for index = 1, 99 do
      local candidate = filesystem:join(folder, base ..
        (index > 1 and ("." .. index) or "") .. "." .. code .. "." .. extension)
      if not filesystem:info(candidate) then
        return filesystem:rename(source, candidate) and candidate or nil
      end
    end
  end

  -- the folder's videos by episode ("1:5"), to name a season's subtitles
  local function episode_videos()
    local directory = video_folder()
    local found = {}
    for _, name in ipairs(directory and filesystem:list(directory, "files") or {}) do
      local season, episode = episode_in(name)
      if episode and VIDEO_TYPES[(name:match("%.(%w+)$") or ""):lower()] then
        found[season .. ":" .. episode] = name:gsub("%.[^.]+$", "")
      end
    end
    return found
  end

  local function load(item, path, note)
    mp.command_native_async({"sub-add", path, "select", item.label, item.code},
      function(success)
        state.loading_id = nil
        if success then
          mp.set_property_native("sub-visibility", true)
          toast:success(note or "Subtitle added", {icon = "subtitles", duration = 3})
          args.set_settings_page("subtitles")
        else
          toast:error("Could not load the subtitle", {duration = 3})
        end
        render()
      end)
  end

  -- downloads into the subtitle folder and unzips into a work folder there;
  -- the subtitles are moved out (a season's all, each named after its
  -- episode's video), then the zip and the work folder with anything else
  -- from the zip are deleted. For a stream it all stays in the cache
  function service:download(item)
    if not item or not item.subtitle or state.loading_id then return end
    local folder, cached = subtitle_folder()
    if not folder then return end
    local _, video_base = video_folder()
    local id = request_id
    local work = filesystem:join(folder, "material-osc-" .. tostring(item.id))
    if cached then cached_downloads[work] = true end
    local archive = work .. ".zip"
    local function failed(message)
      filesystem:remove(archive)
      filesystem:remove_tree_async(work)
      if id ~= request_id then return end
      state.loading_id = nil
      toast:error(message, {duration = 3})
      render()
    end
    -- the work folder goes unless the loaded subtitle is still in it
    local function finish(path, note)
      if path:find(work, 1, true) ~= 1 then filesystem:remove_tree_async(work) end
      load(item, path, note)
    end
    state.loading_id = item.id
    render()
    filesystem:ensure_directory_async(folder, function(ready)
      if id ~= request_id then return end
      if not ready then return failed("Can't save subtitles in " .. folder) end
      http:download(API .. "/subtitles/" .. tostring(item.id) .. "/download", archive, {
        headers = headers("application/zip, */*"), user_agent = USER_AGENT,
        connect_timeout = 10, max_time = 60, fail = false
      }, function(ok, response)
        if id ~= request_id then return filesystem:remove(archive) end
        local contents = ok and filesystem:read(archive) or ""
        local message = problem(ok, response,
          contents:sub(1, 1) == "{" and utils.parse_json(contents) or nil)
        if message then return failed(message) end
        if contents:sub(1, 2) ~= "PK" then
          -- a subtitle sent as is
          if not (contents:match("%-%->") or contents:match("%[Script Info%]")) then
            return failed("Could not download the subtitle")
          end
          local plain = work .. (contents:match("%[Script Info%]") and ".ass" or ".srt")
          if cached then cached_downloads[plain] = true end
          filesystem:rename(archive, plain)
          return finish(not cached and place(plain, folder, item.code, video_base) or plain)
        end
        filesystem:extract_archive(archive, work, function(extracted)
          filesystem:remove(archive)
          if id ~= request_id then return filesystem:remove_tree_async(work) end
          -- largest first: full subtitles over forced ones
          local files = extracted and subtitle_files(work, {}, 0) or {}
          table.sort(files, function(a, b) return a.size > b.size end)
          -- one file per episode; several episodes make a season pack
          local episodes, count = {}, 0
          for _, file in ipairs(files) do
            local season, episode = episode_in(file.name)
            local key = episode and (season .. ":" .. episode)
            if key and not episodes[key] then episodes[key], count = file, count + 1 end
          end
          local current_key = target.episode and
            string.format("%d:%d", target.season or 1, target.episode)
          if count > 1 and not cached then
            local videos, saved, current = episode_videos(), 0, nil
            for key, file in pairs(episodes) do
              local path = place(file.path, folder, item.code,
                videos[key] or file.name:gsub("%.[^.]+$", ""))
              if path then saved = saved + 1 end
              if key == current_key then current = path or file.path end
            end
            local note = string.format("Saved %d subtitles in %s", saved,
              folder:match("([^/\\]+)[/\\]*$") or folder)
            if current then return finish(current, note) end
            filesystem:remove_tree_async(work)
            state.loading_id = nil
            toast:info(note .. (target.episode and string.format("; none for S%02dE%02d",
              target.season or 1, target.episode) or ""), {icon = "subtitles", duration = 4})
            return render()
          end
          local chosen = files[1]
          if current_key and count > 0 then
            chosen = episodes[current_key]
            if not chosen then
              return failed(string.format("No file for S%02dE%02d in the download",
                target.season or 1, target.episode))
            end
          end
          if not chosen then return failed("No subtitle file in the download") end
          finish(not cached and place(chosen.path, folder, item.code, video_base) or chosen.path)
        end)
      end)
    end)
  end

  -- rows for the results page; a status row with search set searches again
  function service:rows()
    if state.status == "searching" then
      return {{id = "status", label = "Searching SubSource…", loading = true}}
    end
    if state.status == "idle" or state.status == "error" then
      return {{id = "status", search = true,
        label = state.message or "Search SubSource",
        details = "Select to search for this video"}}
    end
    if #state.items == 0 then
      return {{id = "status", label = "No subtitles found", details = state.query}}
    end
    local rows = {}
    for index, item in ipairs(state.items) do
      rows[index] = {id = item.id, subtitle = true, label = item.label,
        details = item.details, code = item.code,
        loading = item.id == state.loading_id}
    end
    return rows
  end

  -- a new file starts over, and anything still loading is dropped
  function service:reset()
    if operation then operation:cancel() end
    request_id, operation = request_id + 1, nil
    state.status, state.items, state.loading_id = "idle", {}, nil
    state.query, state.message, state.path = nil, nil, nil
  end

  function service:register()
    mp.register_event("start-file", function() self:reset() end)
    mp.register_event("shutdown", function()
      self:reset()
      for path in pairs(cached_downloads) do
        if filesystem:info(path) then filesystem:remove_tree_async(path, nil, true) end
      end
    end)
  end

  return service
end

return subtitle_search
