-- Decode dictionary clips in a background process and play them through the Kindle mixer.
local ffi = require("ffi")
local util = require("ffi/util")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local fs = require("mdict/fs")
local clock = require("mdict/clock")

pcall(ffi.cdef, "int access(const char *pathname, int mode);")

local Audio = {}
Audio.__index = Audio

local CAPS = {
    old = "audio/x-raw-int,endianness=(int)1234,signed=(boolean)true,width=(int)16,depth=(int)16,"
        .. "rate=(int)44100,channels=(int)2",
    new = "audio/x-raw,format=S16LE,layout=interleaved,rate=44100,channels=2",
}
local PCM_BYTES_PER_MS = 44100 * 2 * 2 / 1000
local MAX_PCM_BYTES = 21 * 1024 * 1024 -- about 2 minutes of dictionary audio

local function readProgress(job)
    local n = util.getNonBlockingReadSize(job.fd)
    if n and n > 0 then
        local buf = ffi.new("char[?]", n)
        local got = ffi.C.read(job.fd, buf, n)
        if got > 0 then job.data = job.data .. ffi.string(buf, got) end
    end
end

function Audio.new(decoder)
    if not fs.isFile(decoder) then return nil, _("The Kindle dictionary audio decoder is missing.") end
    local sinks = {}
    for _, player in ipairs({
        { "/usr/bin/gst-launch-1.0", CAPS.new },
        { "/usr/bin/gst-launch-0.10", CAPS.old },
        { "/usr/bin/gst-launch", CAPS.old },
        { "/usr/bin/gst-launch", CAPS.new },
    }) do
        local path = player[1]
        if ffi.C.access(path, 1) == 0 then sinks[#sinks + 1] = player end
    end
    if #sinks == 0 then return nil, _("This Kindle firmware has no dictionary audio player.") end
    return setmetatable({ decoder = decoder, sinks = sinks, serial = 0 }, Audio)
end

function Audio:playAudio(path)
    self:stopAudio()
    local made, pcm = pcall(os.tmpname)
    if not made or not pcm then return nil, _("Could not create a temporary dictionary audio file.") end
    local pid, fd = util.runInSubProcess(function(_, report)
        local rc = util.execute(self.decoder, self.decoder, "-nostdin", "-loglevel", "error", "-y",
            "-protocol_whitelist", "file", "-i", "file:" .. path, "-map", "0:a:0",
            "-vn", "-sn", "-dn", "-ar", "44100", "-ac", "2", "-f", "s16le",
            "-fs", tostring(MAX_PCM_BYTES), "file:" .. pcm)
        local bytes = rc == 0 and (fs.stat(pcm) or 0) or 0
        local result = "decode"
        if bytes >= MAX_PCM_BYTES then
            result = "too-long"
        elseif bytes > 0 then
            util.writeToFD(report, string.format("play %d %.6f\n", math.floor(bytes / PCM_BYTES_PER_MS), clock()))
            for _, sink in ipairs(self.sinks) do
                rc = util.execute(sink[1], sink[1], "-q", "filesrc", "location=" .. pcm, "!", sink[2], "!", "mixersink")
                if rc == 0 then break end
            end
            result = rc == 0 and "done" or "output"
        end
        os.remove(pcm)
        util.writeToFD(report, result .. "\n", true)
    end, true)
    if not pid then
        os.remove(pcm)
        return nil, _("Could not start the Kindle dictionary audio player.")
    end
    -- Set the group from both sides of the fork so an immediate Stop can address it.
    ffi.C.setpgid(pid, pid)
    self.serial = self.serial + 1
    local job = { pid = pid, fd = fd, pcm = pcm, data = "" }
    self.job = job
    local function poll()
        if not util.isSubProcessDone(pid) then return UIManager:scheduleIn(0.25, poll) end
        os.remove(pcm)
        if job.stopped then return end
        readProgress(job)
        ffi.C.close(fd)
        self.job = nil
        local last = job.data:match("([^\n]+)\n$")
        if last == "done" then return end
        local text = _("Could not decode this dictionary audio file.")
        if last == "output" then text = _("Could not play dictionary audio through the Kindle mixer.") end
        if last == "too-long" then text = _("This dictionary audio clip is too long for the Kindle player.") end
        UIManager:show(require("ui/widget/notification"):new{ text = text })
    end
    UIManager:scheduleIn(0.25, poll)
    return true
end

function Audio:audioState()
    local job = self.job
    local status, pos, dur = 0, 0, 0
    if job then
        status = 1
        if not job.start then
            readProgress(job)
            local milliseconds, start = job.data:match("play (%d+) ([%d.]+)\n")
            job.duration, job.start = tonumber(milliseconds), tonumber(start)
        end
        if job.start then
            status, dur = 2, job.duration
            pos = math.max(0, math.min(dur, (clock() - job.start) * 1000))
        end
    end
    return { serial = self.serial, status = status, pos = pos, dur = dur }
end

function Audio:stopAudio()
    local job = self.job
    if not job then return end
    self.job, job.stopped = nil, true
    if not util.isSubProcessDone(job.pid) then
        -- A stop immediately after a tap can precede setpgid() in the child.
        if ffi.C.kill(-job.pid, 9) ~= 0 then ffi.C.kill(job.pid, 9) end
    end
    ffi.C.close(job.fd)
    os.remove(job.pcm)
end

Audio.free = Audio.stopAudio

return Audio
