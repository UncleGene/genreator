--[[
GrReviewCommand — the shared shell of every review menu command: an async task with a
failure handler, the effective config and taxonomy loaded, the selection read, the
decision applied by GrReview, and a summary shown.
]]

local LrApplication     = import 'LrApplication'
local LrDialogs         = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrProgressScope   = import 'LrProgressScope'

local Command = {}

--- @param name    task name and dialog title, e.g. 'Accept Suggestion'
-- @param verb     summary verb, e.g. 'Accepted'
-- @param prepare  optional function(photos, cfg) -> decide | nil (nil cancels quietly);
--                 used by Correct Genres… to show its dialog first
-- @param decide   function(fields) -> decision | nil, reason (when there is no prepare)
-- @param command  the review trail's name for the command (ADR-027), e.g. 'accept'; prepare
--                 may return its own as a second value ('rm:Object'), or a function(photo)
--                 giving each photograph's own
function Command.run(name, verb, prepare, decide, command)
  LrFunctionContext.postAsyncTaskWithContext('Genreator' .. name:gsub('%W', ''), function(context)
    context:addFailureHandler(function(_, message)
      require('GrLog').errorf('%s failed: %s', name, tostring(message))
      LrDialogs.message('Genreator: ' .. name .. ' failed', tostring(message), 'critical')
    end)

    local cfg, cfgErr = require('GrConfig').load()
    if not cfg then
      LrDialogs.message('Genreator: configuration problem', tostring(cfgErr), 'critical')
      return
    end

    local catalog = LrApplication.activeCatalog()
    local photos = catalog:getTargetPhotos() or {}
    if #photos == 0 then
      LrDialogs.message('Genreator', 'Select one or more photographs first.', 'info')
      return
    end

    -- Read before any dialog: the grid the command was chosen in.
    local Collections = require 'GrCollections'
    local grid = Collections.sourceLabel(Collections.activeSource(catalog))
    if prepare then
      decide, command = prepare(photos, cfg, context)
      if not decide then return end
    end
    local now, Metadata = os.time(), require 'GrMetadata'
    local trail
    if type(command) == 'function' then
      trail = function(photo) return Metadata.trailEntry(now, command(photo), #photos, grid) end
    elseif command then
      trail = Metadata.trailEntry(now, command, #photos, grid)
    end

    local Review = require 'GrReview'
    local progress = LrProgressScope {
      title           = string.format('Genreator: %s (%d photographs)', name, #photos),
      functionContext = context,
    }
    progress:setCancelable(true)
    local counts = Review.run(catalog, photos, decide, 'Genreator: ' .. name, progress, trail)
    progress:done()
    local summary = Review.summary(counts, verb)
    require('GrLog').infof('%s on %d selected: %s', name, #photos, (summary:gsub('\n', '; ')))
    LrDialogs.message('Genreator: ' .. name, summary, 'info')
  end)
end

--- Add Genre (op '+') / Remove Genre (op '-') on the selected photographs' list under
-- review (R6.9). The genre is the one of the grid being viewed (a numbered grid in Step 1 · Genres) when there is
-- one — Remove from a genre grid needs no dialog — otherwise a one-menu dialog asks.
function Command.genreEdit(name, op)
  local function prepare(photos, cfg, context)
    local Review = require 'GrReview'
    local genre = require('GrCollections').activeGrid(import('LrApplication').activeCatalog())
    if not genre or op == '+' then
      genre = Command.askGenre(context, name, #photos, op == '+' and genre or nil, string.format(
        'Applies to %d selected photograph%s awaiting review. Accept applies the change.',
        #photos, #photos == 1 and '' or 's'))
      if not genre then return nil end
    end
    return function(fields) return Review.genreEditDecision(fields, genre, op) end,
           (op == '+' and 'add:' or 'rm:') .. genre
  end
  Command.run(name, 'Genre list updated, still awaiting review', prepare, nil)
end

--- Set Primary Genre…: one genre menu, No genre included; each selected photograph gets that
-- primary and keeps its own other genres (Review.setPrimaryDecision). Decides at once.
function Command.setPrimary(name)
  local function prepare(photos, cfg, context)
    local genre = Command.askGenre(context, name, #photos, nil, string.format(
      'Each of the %d selected photograph%s gets this Primary Genre, added to its genres if ' ..
      'missing. Every photograph keeps its own other genres; No genre removes them all. ' ..
      'Keywords are written now.', #photos, #photos == 1 and '' or 's'), true)
    if not genre then return nil end
    local Review = require 'GrReview'
    return function(fields) return Review.setPrimaryDecision(fields, genre) end, 'primary:' .. genre
  end
  Command.run(name, 'Recorded', prepare, nil)
end

--- The codes dialog: a text field, the count it must match and every genre's code.
-- @return the text, or nil when cancelled
local function askCodes(context, name, count, text)
  local LrBinding = import 'LrBinding'
  local LrView    = import 'LrView'
  local legend = {}
  for _, c in ipairs(require('GrReview').primaryCodes()) do
    legend[#legend + 1] = c.code .. ' ' .. c.genre
  end
  local props = LrBinding.makePropertyTable(context)
  props.text = text or ''
  local f = LrView.osFactory()
  local contents = f:column {
    bind_to_object = props,
    spacing = f:control_spacing(),
    f:static_text {
      title = string.format('One code per selected photograph (%d), separated by ";", in the ' ..
        'order of the selection. Each photograph gets that Primary Genre, added to its genres ' ..
        'if missing, and keeps its other genres; - removes them all. You will see every ' ..
        'photograph with its genre before anything is written.', count),
      width_in_chars = 60, height_in_lines = 4,
    },
    f:static_text { title = 'Codes: ' .. table.concat(legend, ', '), width_in_chars = 60, height_in_lines = 2 },
    f:edit_field { value = LrView.bind('text'), width_in_chars = 60, height_in_lines = 4 },
  }
  if LrDialogs.presentModalDialog { title = name, contents = contents, actionVerb = 'Continue' } ~= 'ok' then
    return nil
  end
  return props.text
end

--- The confirmation: each photograph's thumbnail, file name and new Primary Genre, in order.
-- @return true when confirmed
local function confirmCodes(context, name, photos, genres)
  local LrView = import 'LrView'
  local names = LrApplication.activeCatalog():batchGetFormattedMetadata(photos, { 'fileName' }) or {}
  local f = LrView.osFactory()
  local rows = { spacing = f:label_spacing() }
  for i, photo in ipairs(photos) do
    local fileName = names[photo] and names[photo].fileName or '?'
    rows[#rows + 1] = f:row {
      f:catalog_photo { photo = photo, width = 72, height = 72 },
      f:static_text { title = string.format('%d. %s', i, fileName), width_in_chars = 30 },
      f:static_text { title = genres[i], font = '<system/bold>' },
    }
  end
  local contents = f:column {
    spacing = f:control_spacing(),
    f:static_text {
      title = 'Check that each genre is on the right photograph. If the order is wrong, ' ..
        'cancel: nothing is written.',
      width_in_chars = 60, height_in_lines = 2,
    },
    f:scrolled_view { width = 520, height = math.min(480, 80 * #photos + 10), f:column(rows) },
  }
  return LrDialogs.presentModalDialog { title = name, contents = contents, actionVerb = 'Apply' } == 'ok'
end

--- Set Primary Genres from Text… (R6.13): one code per selected photograph, in the order
-- Lightroom gives the selection — the grid's, as checked 2026-12-12; undocumented, and the SDK
-- cannot read the sort, so the confirmation shows each thumbnail with its genre and a mismatch
-- is seen before anything is written. Each photograph then gets its own primary exactly as
-- Set Primary Genre… would give it.
function Command.setPrimariesFromText(name)
  local function prepare(photos, cfg, context)
    local Review = require 'GrReview'
    local text = ''
    local genres
    repeat
      text = askCodes(context, name, #photos, text)
      if not text then return nil end
      local why
      genres, why = Review.parsePrimaryCodes(text, #photos)
      if not genres then
        LrDialogs.message('Genreator: ' .. name, 'Nothing was changed:\n' .. why, 'warning')
      end
    until genres
    if not confirmCodes(context, name, photos, genres) then return nil end
    local byPhoto = {}
    for i, photo in ipairs(photos) do byPhoto[photo] = genres[i] end
    return function(fields, photo) return Review.setPrimaryDecision(fields, byPhoto[photo]) end,
           function(photo) return 'primary:' .. byPhoto[photo] end
  end
  Command.run(name, 'Recorded', prepare, nil)
end

--- A dialog with one genre menu, with No genre when `withNoGenre`. @return the choice, or
-- nil when cancelled.
function Command.askGenre(context, name, count, default, explanation, withNoGenre)
  local LrBinding = import 'LrBinding'
  local LrView    = import 'LrView'
  local Taxonomy  = require 'GrTaxonomy'
  local props = LrBinding.makePropertyTable(context)
  props.genre = default or Taxonomy.genres[1]
  local f = LrView.osFactory()
  local items = {}
  for _, g in ipairs(Taxonomy.genres) do items[#items + 1] = { title = g, value = g } end
  if withNoGenre then items[#items + 1] = { title = Taxonomy.NO_GENRE, value = Taxonomy.NO_GENRE } end
  local contents = f:column {
    bind_to_object = props,
    spacing = f:control_spacing(),
    f:row {
      f:static_text { title = 'Genre:' },
      f:popup_menu { items = items, value = LrView.bind('genre') },
    },
    f:static_text { title = explanation, width_in_chars = 50, height_in_lines = 3 },
  }
  if LrDialogs.presentModalDialog { title = name, contents = contents, actionVerb = name } ~= 'ok' then
    return nil
  end
  return props.genre
end

return Command
