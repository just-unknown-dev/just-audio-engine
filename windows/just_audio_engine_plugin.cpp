#include "just_audio_engine_plugin.h"
#include "include/just_audio_engine/just_audio_engine_plugin.h"

#include <xaudio2fx.h>
#include <xapobase.h>

#pragma comment(lib, "xaudio2.lib")
#pragma comment(lib, "xapobase.lib")
#pragma comment(lib, "mf.lib")
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfreadwrite.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "propsys.lib")

#include <flutter/standard_method_codec.h>
#include <algorithm>
#include <cmath>
#include <sstream>

namespace just_audio_engine {

// ─── Helpers ─────────────────────────────────────────────────────────────────

namespace {

using Microsoft::WRL::ComPtr;

// [text] (UTF-8) as UTF-16.
std::wstring Widen(const std::string& text) {
    if (text.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
    std::wstring out(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), out.data(), n);
    return out;
}

// A Flutter asset key ("assets/...", "packages/<name>/...") as a file: the
// assets sit beside the executable, in data\flutter_assets.
std::wstring ResolveAssetPath(const std::string& assetPath) {
    wchar_t exePath[MAX_PATH];
    GetModuleFileNameW(nullptr, exePath, MAX_PATH);
    std::wstring dir(exePath);
    dir = dir.substr(0, dir.find_last_of(L'\\'));
    std::wstring rel = Widen(assetPath);
    for (wchar_t& c : rel) { if (c == L'/') c = L'\\'; }
    return dir + L"\\data\\flutter_assets\\" + rel;
}

std::string HrText(const char* what, HRESULT hr) {
    std::ostringstream ss;
    ss << what << " hr=0x" << std::hex << static_cast<unsigned long>(hr);
    return ss.str();
}

constexpr float kPi = 3.14159265358979f;

// Room above a voice's own pitch and speed for doppler: every voice is
// made able to play this much faster than its source.
constexpr float kMaxFrequencyRatio = 4.0f;

// A streamed voice keeps this many buffers queued, each this long.
constexpr UINT32 kStreamBuffers = 3;
constexpr UINT32 kStreamBufferDivisor = 4;   // a quarter of a second

// The equal-power pan law: 0.7071 to each side at the centre, all of the
// sound on one side at either end.
void EqualPower(float pan, float& left, float& right) {
    const float theta = (std::clamp(pan, -1.0f, 1.0f) + 1.0f) * kPi / 4.0f;
    left  = std::cos(theta);
    right = std::sin(theta);
}

// Opens [path] for reading as 16-bit PCM in its own channel count and rate,
// so Media Foundation inserts a decoder and no resampler.
bool OpenPcmReader(const std::wstring& path, ComPtr<IMFSourceReader>& reader,
                   UINT32& channels, UINT32& sampleRate, std::string& errOut) {
    HRESULT hr = MFCreateSourceReaderFromURL(path.c_str(), nullptr, &reader);
    if (FAILED(hr)) { errOut = HrText("MFCreateSourceReaderFromURL", hr); return false; }

    (void)reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE);
    (void)reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), TRUE);

    // The native (possibly compressed) type knows the channels and rate,
    // even for MP3/AAC, before any decoder is inserted.
    ComPtr<IMFMediaType> nativeType;
    hr = reader->GetNativeMediaType(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), 0, &nativeType);
    if (FAILED(hr)) { errOut = HrText("GetNativeMediaType", hr); return false; }

    channels = 0; sampleRate = 0;
    (void)nativeType->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS,       &channels);
    (void)nativeType->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, &sampleRate);
    if (channels == 0 || sampleRate == 0) {
        errOut = "Native media type missing channel/sample-rate; ch=" +
                 std::to_string(channels) + " sr=" + std::to_string(sampleRate);
        return false;
    }

    ComPtr<IMFMediaType> outType;
    (void)MFCreateMediaType(&outType);
    (void)outType->SetGUID   (MF_MT_MAJOR_TYPE,                 MFMediaType_Audio);
    (void)outType->SetGUID   (MF_MT_SUBTYPE,                    MFAudioFormat_PCM);
    (void)outType->SetUINT32 (MF_MT_AUDIO_NUM_CHANNELS,         channels);
    (void)outType->SetUINT32 (MF_MT_AUDIO_SAMPLES_PER_SECOND,   sampleRate);
    (void)outType->SetUINT32 (MF_MT_AUDIO_BITS_PER_SAMPLE,      16);
    (void)outType->SetUINT32 (MF_MT_AUDIO_BLOCK_ALIGNMENT,      channels * 2);
    (void)outType->SetUINT32 (MF_MT_AUDIO_AVG_BYTES_PER_SECOND, sampleRate * channels * 2);
    hr = reader->SetCurrentMediaType(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), nullptr, outType.Get());
    if (FAILED(hr)) { errOut = HrText("SetCurrentMediaType(PCM16)", hr); return false; }
    return true;
}

// Reads at least [frames] more frames (fewer at the end of the file) from
// [reader] as float PCM onto the end of [out], which may hold some already.
// [atEnd] says the file is over. Gives up, failing, once [cancel] is set.
bool ReadFrames(IMFSourceReader* reader, UINT32 channels, size_t frames,
                std::vector<float>& out, bool& atEnd, std::string& errOut,
                const std::atomic<bool>* cancel = nullptr) {
    atEnd = false;
    // On top of what [out] holds: a whole-file decode calls this again and
    // again on the same vector, and a target of [frames] in all would be
    // met at once on every call after the first, ending none of them.
    const size_t want = out.size() + frames * channels;
    while (out.size() < want) {
        if (cancel && cancel->load()) { errOut = "the player was disposed"; return false; }
        DWORD flags = 0;
        ComPtr<IMFSample> sample;
        const HRESULT hr = reader->ReadSample(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM),
                                              0, nullptr, &flags, nullptr, &sample);
        if (FAILED(hr)) { errOut = HrText("ReadSample", hr); return false; }
        if (flags & MF_SOURCE_READERF_ERROR) { errOut = "ReadSample: the reader failed"; return false; }
        if (flags & MF_SOURCE_READERF_ENDOFSTREAM) { atEnd = true; return true; }
        if (!sample) continue;
        ComPtr<IMFMediaBuffer> buffer;
        if (FAILED(sample->ConvertToContiguousBuffer(&buffer))) continue;
        BYTE* data = nullptr; DWORD length = 0;
        if (SUCCEEDED(buffer->Lock(&data, nullptr, &length)) && length > 0) {
            const auto* pcm = reinterpret_cast<const int16_t*>(data);
            const size_t count = length / sizeof(int16_t);
            const size_t at = out.size();
            out.resize(at + count);
            for (size_t i = 0; i < count; ++i) out[at + i] = pcm[i] / 32768.0f;
            (void)buffer->Unlock();
        }
    }
    return true;
}

void SetFloatFormat(WAVEFORMATEX& format, UINT32 channels, UINT32 sampleRate) {
    format.wFormatTag      = WAVE_FORMAT_IEEE_FLOAT;
    format.nChannels       = static_cast<WORD>(channels);
    format.nSamplesPerSec  = sampleRate;
    format.wBitsPerSample  = 32;
    format.nBlockAlign     = static_cast<WORD>(channels * sizeof(float));
    format.nAvgBytesPerSec = sampleRate * format.nBlockAlign;
    format.cbSize          = 0;
}

double Param(const std::map<std::string, double>& params, const char* key, double fallback) {
    auto it = params.find(key);
    return it == params.end() ? fallback : it->second;
}

}  // namespace

// ─── BiquadXapo ──────────────────────────────────────────────────────────────

// One biquad filter (low-pass, high-pass or peaking EQ) as an XAudio2
// effect, for a voice's effect chain. Its settings are fixed when it is
// made: a new chain makes new ones.
class __declspec(uuid("5B0E3E4A-6B2D-4F1C-9A77-2E9C1D0B7F43")) BiquadXapo;

static const XAPO_REGISTRATION_PROPERTIES kBiquadRegistration = {
    __uuidof(BiquadXapo),
    L"just_audio_engine biquad",
    L"Just Unknown",
    1, 0,
    XAPO_FLAG_CHANNELS_MUST_MATCH | XAPO_FLAG_FRAMERATE_MUST_MATCH |
        XAPO_FLAG_BITSPERSAMPLE_MUST_MATCH | XAPO_FLAG_BUFFERCOUNT_MUST_MATCH |
        XAPO_FLAG_INPLACE_SUPPORTED | XAPO_FLAG_INPLACE_REQUIRED,
    1, 1, 1, 1,
};

class __declspec(uuid("5B0E3E4A-6B2D-4F1C-9A77-2E9C1D0B7F43")) BiquadXapo : public CXAPOBase {
public:
    enum class Kind { kLowPass, kHighPass, kPeaking };

    BiquadXapo(Kind kind, float frequency, float q, float gainDb)
        : CXAPOBase(&kBiquadRegistration), kind_(kind), frequency_(frequency),
          q_(q > 0.0f ? q : 0.7071f), gainDb_(gainDb) {}

    STDMETHOD(LockForProcess)(UINT32 inputCount,
                              const XAPO_LOCKFORPROCESS_BUFFER_PARAMETERS* inputs,
                              UINT32 outputCount,
                              const XAPO_LOCKFORPROCESS_BUFFER_PARAMETERS* outputs) override {
        const HRESULT hr = CXAPOBase::LockForProcess(inputCount, inputs, outputCount, outputs);
        if (SUCCEEDED(hr) && inputCount > 0 && inputs[0].pFormat) {
            stride_ = inputs[0].pFormat->nChannels;
            Design(static_cast<float>(inputs[0].pFormat->nSamplesPerSec));
            Reset();
        }
        return hr;
    }

    STDMETHOD_(void, Process)(UINT32 inputCount,
                              const XAPO_PROCESS_BUFFER_PARAMETERS* inputs,
                              UINT32 outputCount,
                              XAPO_PROCESS_BUFFER_PARAMETERS* outputs,
                              BOOL isEnabled) override {
        if (inputCount == 0 || outputCount == 0) return;
        const XAPO_PROCESS_BUFFER_PARAMETERS& in = inputs[0];
        XAPO_PROCESS_BUFFER_PARAMETERS& out = outputs[0];
        out.ValidFrameCount = in.ValidFrameCount;
        out.BufferFlags = in.BufferFlags;
        if (in.BufferFlags == XAPO_BUFFER_SILENT) { Reset(); return; }
        if (!isEnabled) return;
        // In place: the input buffer is the output buffer.
        float* data = static_cast<float*>(in.pBuffer);
        const UINT32 channels = std::min<UINT32>(stride_, kMaxChannels);
        for (UINT32 f = 0; f < in.ValidFrameCount; ++f) {
            float* frame = data + static_cast<size_t>(f) * stride_;
            for (UINT32 c = 0; c < channels; ++c) {
                State& s = state_[c];
                const float x = frame[c];
                const float y = b0_ * x + b1_ * s.x1 + b2_ * s.x2 - a1_ * s.y1 - a2_ * s.y2;
                s.x2 = s.x1; s.x1 = x;
                s.y2 = s.y1; s.y1 = y;
                frame[c] = y;
            }
        }
    }

private:
    static constexpr UINT32 kMaxChannels = 8;
    struct State { float x1 = 0, x2 = 0, y1 = 0, y2 = 0; };

    // The RBJ cookbook's coefficients, for [rate].
    void Design(float rate) {
        const float f = std::clamp(frequency_, 10.0f, rate * 0.49f);
        const float w0 = 2.0f * kPi * f / rate;
        const float cosW = std::cos(w0);
        const float alpha = std::sin(w0) / (2.0f * q_);
        float b0, b1, b2, a0, a1, a2;
        switch (kind_) {
            case Kind::kLowPass:
                b0 = (1 - cosW) / 2; b1 = 1 - cosW; b2 = (1 - cosW) / 2;
                a0 = 1 + alpha; a1 = -2 * cosW; a2 = 1 - alpha;
                break;
            case Kind::kHighPass:
                b0 = (1 + cosW) / 2; b1 = -(1 + cosW); b2 = (1 + cosW) / 2;
                a0 = 1 + alpha; a1 = -2 * cosW; a2 = 1 - alpha;
                break;
            default: {
                const float a = std::pow(10.0f, gainDb_ / 40.0f);
                b0 = 1 + alpha * a; b1 = -2 * cosW; b2 = 1 - alpha * a;
                a0 = 1 + alpha / a; a1 = -2 * cosW; a2 = 1 - alpha / a;
                break;
            }
        }
        b0_ = b0 / a0; b1_ = b1 / a0; b2_ = b2 / a0;
        a1_ = a1 / a0; a2_ = a2 / a0;
    }

    void Reset() { for (State& s : state_) s = State{}; }

    Kind  kind_;
    float frequency_, q_, gainDb_;
    UINT32 stride_ = 1;
    float b0_ = 1, b1_ = 0, b2_ = 0, a1_ = 0, a2_ = 0;
    State state_[kMaxChannels];
};

// ─── JustAudioEnginePlayer ───────────────────────────────────────────────────

JustAudioEnginePlayer::JustAudioEnginePlayer() {}

JustAudioEnginePlayer::~JustAudioEnginePlayer() { Dispose(false); }

void JustAudioEnginePlayer::SetNotifier(HWND view, UINT message) {
    notifyView_ = view;
    notifyMessage_ = message;
}

bool JustAudioEnginePlayer::Initialize() {
    // The player lives as long as the process, but the Dart side does not: a
    // hot restart starts a new isolate that initializes again without ever
    // having disposed. Start clean: creating a second XAudio2 engine over
    // the first would release it under its live voices, which keep playing
    // and crash the next Dispose().
    if (xaudio2_ || masterVoice_ || mfStarted_ || worker_.joinable()) Dispose();

    // CoInitializeEx may return S_FALSE (already init on this thread) or
    // RPC_E_CHANGED_MODE (Flutter uses STA). In all cases COM is usable;
    // only call CoUninitialize if we were the one to initialize it.
    HRESULT coResult = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    coInitialized_ = (coResult == S_OK);

    if (!StartAudio()) {
        if (!mfStarted_ && coInitialized_) { CoUninitialize(); coInitialized_ = false; }
        return false;
    }

    StartWorker();
    return true;
}

void JustAudioEnginePlayer::InitializeAsync(InitDone done) {
    // No way back to the platform thread later: here.
    if (!notifyView_) {
        const bool ok = Initialize();
        if (done) done(ok);
        return;
    }
    // Start clean, as Initialize does (a hot restart).
    if (xaudio2_ || masterVoice_ || mfStarted_ || worker_.joinable()) Dispose();
    initDone_ = std::move(done);
    StartWorker();
    {
        std::lock_guard<std::mutex> work(workMutex_);
        startWanted_ = true;
    }
    workCv_.notify_one();
}

bool JustAudioEnginePlayer::StartAudio() {
    HRESULT hr = MFStartup(MF_VERSION);
    if (FAILED(hr)) {
        OutputDebugStringA(("[JustAudio] " + HrText("MFStartup", hr) + "\n").c_str());
        return false;
    }
    mfStarted_ = true;

    hr = XAudio2Create(&xaudio2_, 0, XAUDIO2_DEFAULT_PROCESSOR);
    if (FAILED(hr)) {
        OutputDebugStringA(("[JustAudio] " + HrText("XAudio2Create", hr) + "\n").c_str());
        return false;
    }

    hr = xaudio2_->CreateMasteringVoice(&masterVoice_);
    if (FAILED(hr)) {
        OutputDebugStringA(("[JustAudio] " + HrText("CreateMasteringVoice", hr) + "\n").c_str());
        return false;
    }

    // Pans route into the device's front left and right, whatever its
    // channel count. A new session starts at full global volume.
    XAUDIO2_VOICE_DETAILS details{};
    masterVoice_->GetVoiceDetails(&details);
    masterChannels_ = details.InputChannels > 0 ? details.InputChannels : 2;
    globalVolume_ = 1.0f;
    return true;
}

void JustAudioEnginePlayer::Dispose(bool answer) {
    // No fade, feed or load runs past here.
    StopWorker();

    std::vector<LoadDone> unanswered;
    {
        std::lock_guard<std::mutex> work(workMutex_);
        for (LoadJob& job : loadJobs_) unanswered.push_back(std::move(job.done));
        loadJobs_.clear();
    }
    {
        std::lock_guard<std::mutex> lock(mutex_);
        for (auto& [id, voice] : voices_) {
            if (voice->xvoice) {
                // DestroyVoice waits for the audio thread to be done with it.
                voice->xvoice->Stop();
                voice->xvoice->DestroyVoice();
                voice->xvoice = nullptr;
            }
        }
        voices_.clear();
        sources_.clear();
        callbacks_.clear();

        if (masterVoice_) { masterVoice_->DestroyVoice(); masterVoice_ = nullptr; }
        if (xaudio2_) xaudio2_.Reset();

        if (mfStarted_)     { MFShutdown();    mfStarted_     = false; }
        if (coInitialized_) { CoUninitialize(); coInitialized_ = false; }
    }

    // Ended events of voices that are gone are for no one. The id counters
    // are kept, so a late callback never names a voice made after this.
    std::vector<LoadResult> loaded;
    {
        std::lock_guard<std::mutex> pending(pendingMutex_);
        pendingEnded_.clear();
        loaded.swap(pendingLoads_);
        startDone_ = false;
    }
    InitDone starting = std::move(initDone_);
    initDone_ = nullptr;
    if (!answer) return;
    // A start or a load still waiting is answered: the player it was for is
    // gone.
    if (starting) starting(false);
    for (LoadDone& done : unanswered) if (done) done("", "the player was disposed");
    for (LoadResult& result : loaded) if (result.done) result.done("", "the player was disposed");
}

// ─── Worker ──────────────────────────────────────────────────────────────────

void JustAudioEnginePlayer::StartWorker() {
    {
        std::lock_guard<std::mutex> work(workMutex_);
        workStop_ = false;
        workWanted_ = false;
        startWanted_ = false;
    }
    workCancel_ = false;
    worker_ = std::thread([this]() { WorkerLoop(); });
}

void JustAudioEnginePlayer::StopWorker() {
    {
        std::lock_guard<std::mutex> work(workMutex_);
        workStop_ = true;
    }
    // A decode or a stream read under way stops at its next sample: this
    // runs on the platform thread, and the join must not wait on a whole
    // file.
    workCancel_ = true;
    workCv_.notify_all();
    if (worker_.joinable()) worker_.join();
}

void JustAudioEnginePlayer::WakeWorker() {
    {
        std::lock_guard<std::mutex> work(workMutex_);
        workWanted_ = true;
    }
    workCv_.notify_one();
}

void JustAudioEnginePlayer::WorkerLoop() {
    // Media Foundation readers are made and read on this thread.
    const HRESULT co = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    bool fading = false;
    for (;;) {
        LoadJob job;
        bool haveJob = false;
        bool start = false;
        {
            std::unique_lock<std::mutex> work(workMutex_);
            // A fade steps every 10 ms; streams are topped up at least
            // every 100 ms, and whenever a buffer of theirs ends.
            workCv_.wait_for(work, std::chrono::milliseconds(fading ? 10 : 100), [this]() {
                return workStop_ || workWanted_ || startWanted_ || !loadJobs_.empty();
            });
            if (workStop_) break;
            workWanted_ = false;
            start = startWanted_;
            startWanted_ = false;
            if (!start && !loadJobs_.empty()) {
                job = std::move(loadJobs_.front());
                loadJobs_.pop_front();
                haveJob = true;
            }
        }
        if (start) {
            // Opening the device; the platform thread hears when it is open.
            const bool ok = StartAudio();
            {
                std::lock_guard<std::mutex> pending(pendingMutex_);
                startDone_ = true;
                startOk_ = ok;
            }
            Post();
            continue;
        }
        if (haveJob) RunLoad(job);
        {
            std::lock_guard<std::mutex> lock(mutex_);
            fading = StepFades();
        }
        FeedStreams();
    }
    if (SUCCEEDED(co)) CoUninitialize();
}

bool JustAudioEnginePlayer::StepFades() {
    const auto now = std::chrono::steady_clock::now();
    bool running = false;
    for (auto& [id, voice] : voices_) {
        AudioVoice& v = *voice;
        if (!v.fading || !v.xvoice) continue;
        const double elapsed = std::chrono::duration<double, std::milli>(now - v.fadeStart).count();
        float t = v.fadeMs > 0 ? static_cast<float>(elapsed / v.fadeMs) : 1.0f;
        if (t >= 1.0f) {
            t = 1.0f;
            v.fading = false;
        } else {
            running = true;
        }
        v.volume = v.fadeFrom + (v.fadeTo - v.fadeFrom) * t;
        (void)v.xvoice->SetVolume(v.volume);
    }
    return running;
}

void JustAudioEnginePlayer::FeedStreams() {
    struct Want {
        std::shared_ptr<AudioVoice> voice;
        std::shared_ptr<StreamFeed> feed;
        std::shared_ptr<AudioSource> source;
        UINT32 buffers;
        bool loop;
    };
    std::vector<Want> wants;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        for (auto& [id, voice] : voices_) {
            if (!voice->feed || !voice->xvoice || voice->feed->finished) continue;
            XAUDIO2_VOICE_STATE state{};
            voice->xvoice->GetState(&state, XAUDIO2_VOICE_NOSAMPLESPLAYED);
            // The buffers XAudio2 has finished are at the front: let them go.
            auto& queued = voice->feed->queued;
            while (queued.size() > state.BuffersQueued) queued.pop_front();
            if (state.BuffersQueued < kStreamBuffers) {
                wants.push_back({voice, voice->feed, voice->source,
                                 kStreamBuffers - state.BuffersQueued, voice->loop});
            }
        }
    }

    for (Want& want : wants) {
        // The player is going: its voices are not fed again.
        if (workCancel_.load()) return;
        StreamFeed& feed = *want.feed;
        const UINT32 channels = want.source->format.nChannels;
        const UINT32 rate = want.source->format.nSamplesPerSec;
        std::string error;
        if (!feed.opened) {
            feed.opened = true;
            UINT32 ch = 0, sr = 0;
            if (!OpenPcmReader(want.source->path, feed.reader, ch, sr, error) || ch != channels || sr != rate) {
                OutputDebugStringA(("[JustAudio] stream: " + error + "\n").c_str());
                feed.reader.Reset();
            }
        }
        // Decoded outside the lock: it takes a while.
        std::vector<std::vector<float>> chunks;
        bool last = !feed.reader;
        bool rewound = false;
        for (UINT32 i = 0; i < want.buffers && !last; ++i) {
            std::vector<float> chunk;
            bool atEnd = false;
            if (!ReadFrames(feed.reader.Get(), channels, rate / kStreamBufferDivisor, chunk, atEnd, error,
                            &workCancel_)) {
                // Stopped by Dispose: the voice is not ended here; Dispose
                // destroys it.
                if (workCancel_.load()) return;
                OutputDebugStringA(("[JustAudio] stream: " + error + "\n").c_str());
                last = true;
            } else if (atEnd) {
                if (want.loop && !(rewound && chunk.empty())) {
                    // Round again, from the start.
                    PROPVARIANT start;
                    PropVariantInit(&start);
                    start.vt = VT_I8;
                    start.hVal.QuadPart = 0;
                    last = FAILED(feed.reader->SetCurrentPosition(GUID_NULL, start));
                    rewound = true;
                } else {
                    last = true;
                }
            } else {
                rewound = false;
            }
            if (!chunk.empty()) chunks.push_back(std::move(chunk));
        }

        std::lock_guard<std::mutex> lock(mutex_);
        IXAudio2SourceVoice* xvoice = want.voice->xvoice;
        if (!xvoice) continue;   // Stopped while it read.
        for (size_t i = 0; i < chunks.size(); ++i) {
            feed.queued.push_back(std::move(chunks[i]));
            const std::vector<float>& data = feed.queued.back();
            XAUDIO2_BUFFER buffer{};
            buffer.pAudioData = reinterpret_cast<const BYTE*>(data.data());
            buffer.AudioBytes = static_cast<UINT32>(data.size() * sizeof(float));
            if (last && i + 1 == chunks.size()) buffer.Flags = XAUDIO2_END_OF_STREAM;
            if (FAILED(xvoice->SubmitSourceBuffer(&buffer))) feed.queued.pop_back();
        }
        if (last) {
            feed.finished = true;
            if (chunks.empty()) {
                // The file ended on a buffer already queued: a frame of
                // silence carries the end.
                feed.queued.emplace_back(channels, 0.0f);
                const std::vector<float>& data = feed.queued.back();
                XAUDIO2_BUFFER buffer{};
                buffer.pAudioData = reinterpret_cast<const BYTE*>(data.data());
                buffer.AudioBytes = static_cast<UINT32>(data.size() * sizeof(float));
                buffer.Flags = XAUDIO2_END_OF_STREAM;
                if (FAILED(xvoice->SubmitSourceBuffer(&buffer))) feed.queued.pop_back();
            }
        }
    }
}

// ─── Sources ─────────────────────────────────────────────────────────────────

bool JustAudioEnginePlayer::LoadPCMFromFile(const std::wstring& path, AudioSource& out, std::string& errOut,
                                            const std::atomic<bool>* cancel) {
    ComPtr<IMFSourceReader> reader;
    UINT32 channels = 0, sampleRate = 0;
    if (!OpenPcmReader(path, reader, channels, sampleRate, errOut)) return false;

    std::vector<float> samples;
    bool atEnd = false;
    // The whole file: read until its end, a second at a time.
    while (!atEnd) {
        // Checked here as well as in ReadFrames, so that no way round this
        // loop can keep Dispose waiting.
        if (cancel && cancel->load()) { errOut = "the player was disposed"; return false; }
        const size_t had = samples.size();
        if (!ReadFrames(reader.Get(), channels, sampleRate, samples, atEnd, errOut, cancel)) {
            // Disposed meanwhile: nothing to keep. A bad sample: keep what
            // came before it.
            if (cancel && cancel->load()) return false;
            break;
        }
        // A read that is neither the end nor any further would go round
        // for ever.
        if (!atEnd && samples.size() == had) {
            errOut = "the decoder read nothing";
            break;
        }
    }
    if (samples.empty()) {
        if (errOut.empty()) errOut = "no audio data read";
        return false;
    }
    out.pcmData.resize(samples.size() * sizeof(float));
    std::memcpy(out.pcmData.data(), samples.data(), out.pcmData.size());
    SetFloatFormat(out.format, channels, sampleRate);
    out.frames = static_cast<UINT32>(samples.size() / channels);
    return true;
}

bool JustAudioEnginePlayer::ProbeFile(const std::wstring& path, AudioSource& out, std::string& errOut) {
    ComPtr<IMFSourceReader> reader;
    UINT32 channels = 0, sampleRate = 0;
    if (!OpenPcmReader(path, reader, channels, sampleRate, errOut)) return false;
    SetFloatFormat(out.format, channels, sampleRate);
    out.stream = true;
    out.path = path;
    return true;
}

std::string JustAudioEnginePlayer::AddSource(std::shared_ptr<AudioSource> source) {
    std::lock_guard<std::mutex> lock(mutex_);
    std::string id = "src_" + std::to_string(++sourceCounter_);
    sources_[id] = std::move(source);
    return id;
}

void JustAudioEnginePlayer::RunLoad(LoadJob& job) {
    auto source = std::make_shared<AudioSource>();
    std::string error;
    const std::wstring path = ResolveAssetPath(job.assetPath);
    const bool ok = job.stream ? ProbeFile(path, *source, error)
                               : LoadPCMFromFile(path, *source, error, &workCancel_);
    std::string id = ok ? AddSource(std::move(source)) : std::string();
    {
        std::lock_guard<std::mutex> pending(pendingMutex_);
        pendingLoads_.push_back({std::move(job.done), std::move(id), std::move(error)});
    }
    Post();
}

void JustAudioEnginePlayer::LoadSource(const std::string& assetPath, bool stream, LoadDone done) {
    bool queued = false;
    if (notifyView_ && worker_.joinable()) {
        std::lock_guard<std::mutex> work(workMutex_);
        if (!workStop_) {
            loadJobs_.push_back({assetPath, stream, std::move(done)});
            queued = true;
        }
    }
    if (queued) {
        workCv_.notify_one();
        return;
    }
    // No way back to the platform thread later (or not started): here.
    auto source = std::make_shared<AudioSource>();
    std::string error;
    const std::wstring path = ResolveAssetPath(assetPath);
    const bool ok = stream ? ProbeFile(path, *source, error) : LoadPCMFromFile(path, *source, error);
    const std::string id = ok ? AddSource(std::move(source)) : std::string();
    if (done) done(id, error);
}

size_t JustAudioEnginePlayer::SourceBytes(const std::string& sourceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = sources_.find(sourceId);
    return it == sources_.end() || !it->second ? 0 : it->second->pcmData.size();
}

void JustAudioEnginePlayer::DisposeSource(const std::string& sourceId) {
    // Voices playing it hold it too, and play on to their end.
    std::lock_guard<std::mutex> lock(mutex_);
    sources_.erase(sourceId);
}

// ─── Voices ──────────────────────────────────────────────────────────────────

std::string JustAudioEnginePlayer::PlayVoice(
    const std::string& sourceId,
    float volume, bool loop, float pan, float pitch, float speed,
    bool spatial, float lowPass)
{
    std::lock_guard<std::mutex> lock(mutex_);
    if (!xaudio2_) return "";

    auto sit = sources_.find(sourceId);
    if (sit == sources_.end()) return "";

    std::shared_ptr<AudioSource> src = sit->second;
    std::string voiceId = "v_" + std::to_string(++voiceCounter_);

    auto cb = std::make_shared<VoiceCallback>();
    const std::string capturedId = voiceId;
    cb->onEnd = [this, capturedId]() { EmitVoiceEnded(capturedId); };
    if (src->stream) cb->onBufferEnd = [this]() { WakeWorker(); };

    IXAudio2SourceVoice* xvoice = nullptr;
    // A spatial voice can be muffled: it needs XAudio2's per-voice filter.
    HRESULT hr = xaudio2_->CreateSourceVoice(
        &xvoice, &src->format, spatial ? XAUDIO2_VOICE_USEFILTER : 0,
        kMaxFrequencyRatio, cb.get());
    if (FAILED(hr)) return "";

    auto voice          = std::make_shared<AudioVoice>();
    voice->xvoice       = xvoice;
    voice->source       = src;
    voice->volume       = volume;
    voice->pan          = pan;
    voice->pitch        = pitch;
    voice->speed        = speed;
    voice->channels     = src->format.nChannels;
    voice->sampleRate   = src->format.nSamplesPerSec;
    voice->spatial      = spatial;
    voice->loop         = loop;

    if (src->stream) {
        // Fed by the worker as it plays.
        voice->feed = std::make_shared<StreamFeed>();
    } else {
        XAUDIO2_BUFFER buf{};
        buf.pAudioData = src->pcmData.data();
        buf.AudioBytes = static_cast<UINT32>(src->pcmData.size());
        buf.Flags      = XAUDIO2_END_OF_STREAM;
        buf.LoopCount  = loop ? XAUDIO2_LOOP_INFINITE : 0;
        (void)xvoice->SubmitSourceBuffer(&buf);
    }

    // The voice's own volume: the global one is the mastering voice's.
    (void)xvoice->SetVolume(volume);
    ApplyPan(*voice);
    ApplyRate(*voice);
    ApplyLowPass(*voice, lowPass);
    (void)xvoice->Start();

    voices_[voiceId]    = voice;
    callbacks_[voiceId] = cb;
    if (src->stream) WakeWorker();
    return voiceId;
}

void JustAudioEnginePlayer::StopVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    StopVoiceLocked(voiceId);
}

void JustAudioEnginePlayer::StopVoiceLocked(const std::string& voiceId) {
    auto it = voices_.find(voiceId);
    if (it == voices_.end()) return;
    if (it->second->xvoice) {
        // DestroyVoice waits for the audio thread to be done with it; only
        // then do its buffers (and its source) go, with the voice.
        it->second->xvoice->Stop();
        it->second->xvoice->DestroyVoice();
        it->second->xvoice = nullptr;
    }
    voices_.erase(it);
    callbacks_.erase(voiceId);
}

void JustAudioEnginePlayer::PauseVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end() && it->second->xvoice)
        it->second->xvoice->Stop();
}

void JustAudioEnginePlayer::ResumeVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end() && it->second->xvoice)
        (void)it->second->xvoice->Start();
}

void JustAudioEnginePlayer::SetVolumeLocked(AudioVoice& voice, float volume) {
    // A volume set takes over from a fade.
    voice.fading = false;
    voice.volume = volume;
    if (voice.xvoice) (void)voice.xvoice->SetVolume(volume);
}

void JustAudioEnginePlayer::SetVoiceVolume(const std::string& voiceId, float volume) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) SetVolumeLocked(*it->second, volume);
}

void JustAudioEnginePlayer::SetVoiceLoop(const std::string& voiceId, bool loop) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto vit = voices_.find(voiceId);
    if (vit == voices_.end() || !vit->second->xvoice) return;
    AudioVoice& voice = *vit->second;
    if (voice.loop == loop) return;
    if (voice.feed) {
        // The feed reads it: at the end of the file it goes round, or ends.
        voice.loop = loop;
        return;
    }
    auto cit = callbacks_.find(voiceId);
    if (cit == callbacks_.end() || !voice.source) return;
    const AudioSource& src = *voice.source;

    XAUDIO2_VOICE_STATE state{};
    voice.xvoice->GetState(&state, XAUDIO2_VOICE_NOSAMPLESPLAYED);
    // Played out already: its end is on the way, and nothing is left to loop.
    if (state.BuffersQueued == 0) return;
    voice.loop = loop;

    if (loop) {
        // XAudio2 cannot make a buffer it is playing loop: queue the sound
        // again, looping, behind the pass that is playing, whose end is then
        // not the voice's end.
        XAUDIO2_BUFFER buf{};
        buf.pAudioData = src.pcmData.data();
        buf.AudioBytes = static_cast<UINT32>(src.pcmData.size());
        buf.Flags      = XAUDIO2_END_OF_STREAM;
        buf.LoopCount  = XAUDIO2_LOOP_INFINITE;
        if (SUCCEEDED(voice.xvoice->SubmitSourceBuffer(&buf))) ++cit->second->skipEnds;
        return;
    }
    // A looping copy that still waits behind a single pass (its end not yet
    // skipped): drop it, and that pass ends the voice after all.
    int waiting = 1;
    if (cit->second->skipEnds.compare_exchange_strong(waiting, 0)) {
        if (cit->second->buffersStarted.load() > 0) {
            // The single pass is playing: a flush keeps it, and drops the copy.
            (void)voice.xvoice->FlushSourceBuffers();
        } else {
            // Nothing has played yet, and a flush would take the single pass
            // as well: queue it afresh, on its own.
            (void)voice.xvoice->Stop();
            (void)voice.xvoice->FlushSourceBuffers();
            XAUDIO2_BUFFER buf{};
            buf.pAudioData = src.pcmData.data();
            buf.AudioBytes = static_cast<UINT32>(src.pcmData.size());
            buf.Flags      = XAUDIO2_END_OF_STREAM;
            (void)voice.xvoice->SubmitSourceBuffer(&buf);
            (void)voice.xvoice->Start();
        }
    } else {
        // Finish the pass that is playing, then end as a one-shot does.
        (void)voice.xvoice->ExitLoop();
    }
}

void JustAudioEnginePlayer::SetVoicePan(const std::string& voiceId, float pan) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second->pan = pan;
        ApplyPan(*it->second);
    }
}

void JustAudioEnginePlayer::SetVoicePitch(const std::string& voiceId, float pitch) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second->pitch = pitch;
        ApplyRate(*it->second);
    }
}

void JustAudioEnginePlayer::SetVoiceSpeed(const std::string& voiceId, float speed) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second->speed = speed;
        ApplyRate(*it->second);
    }
}

bool JustAudioEnginePlayer::IsVoiceActive(const std::string& voiceId) {
    // A voice is there until it is stopped or its end is sent (at once).
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = voices_.find(voiceId);
    return it != voices_.end() && it->second->xvoice != nullptr;
}

void JustAudioEnginePlayer::SetVoiceProtected(const std::string& voiceId, bool protect) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end())
        it->second->isProtected = protect;
}

void JustAudioEnginePlayer::FadeVoiceVolume(
    const std::string& voiceId, float target, int durationMs)
{
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = voices_.find(voiceId);
        if (it == voices_.end()) return;
        AudioVoice& v = *it->second;
        if (durationMs <= 0) {
            SetVolumeLocked(v, target);
            return;
        }
        // From where it is now: a fade already running stops there.
        v.fadeFrom  = v.volume;
        v.fadeTo    = target;
        v.fadeMs    = durationMs;
        v.fadeStart = std::chrono::steady_clock::now();
        v.fading    = true;
    }
    WakeWorker();
}

void JustAudioEnginePlayer::CancelVoiceFade(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end())
        it->second->fading = false;
}

void JustAudioEnginePlayer::SetGlobalVolume(float volume) {
    std::lock_guard<std::mutex> lock(mutex_);
    globalVolume_ = std::clamp(volume, 0.0f, 1.0f);
    if (masterVoice_) (void)masterVoice_->SetVolume(globalVolume_);
}

void JustAudioEnginePlayer::SetVoiceMixes(
    const std::vector<std::string>& ids, const std::vector<double>& values)
{
    std::lock_guard<std::mutex> lock(mutex_);
    if (!xaudio2_) return;
    // One operation set: every voice in the batch moves in the same audio
    // frame, when it is committed.
    if (++operationSet_ == XAUDIO2_COMMIT_NOW || operationSet_ == XAUDIO2_INVALID_OPSET)
        operationSet_ = 1;
    const UINT32 opSet = operationSet_;
    bool any = false;
    for (size_t i = 0; i < ids.size() && (i + 1) * 4 <= values.size(); ++i) {
        auto it = voices_.find(ids[i]);
        if (it == voices_.end() || !it->second->xvoice) continue;
        AudioVoice& voice = *it->second;
        const double* mix = &values[i * 4];
        // A placed voice's gain is the mix's: a fade on it stops.
        voice.fading = false;
        voice.volume = std::clamp(static_cast<float>(mix[0]), 0.0f, 1.0f);
        voice.pan    = static_cast<float>(mix[1]);
        voice.pitch  = static_cast<float>(mix[2]);
        (void)voice.xvoice->SetVolume(voice.volume, opSet);
        ApplyPan(voice, opSet);
        ApplyRate(voice, opSet);
        ApplyLowPass(voice, static_cast<float>(mix[3]), opSet);
        any = true;
    }
    if (any) (void)xaudio2_->CommitChanges(opSet);
}

void JustAudioEnginePlayer::SetVolumes(
    const std::vector<std::string>& ids, const std::vector<double>& values)
{
    std::lock_guard<std::mutex> lock(mutex_);
    for (size_t i = 0; i < ids.size() && i < values.size(); ++i) {
        auto it = voices_.find(ids[i]);
        if (it != voices_.end()) SetVolumeLocked(*it->second, static_cast<float>(values[i]));
    }
}

void JustAudioEnginePlayer::StopVoices(const std::vector<std::string>& ids) {
    std::lock_guard<std::mutex> lock(mutex_);
    for (const auto& id : ids) StopVoiceLocked(id);
}

void JustAudioEnginePlayer::ApplyPan(AudioVoice& voice, UINT32 operationSet) {
    if (!voice.xvoice || !masterVoice_) return;
    const UINT32 src = voice.channels;
    const UINT32 dst = masterChannels_;
    // A mono device, or a surround source left as it is: XAudio2's own mix.
    if (src == 0 || dst < 2 || (src > 2 && !voice.spatial)) return;

    // Levels from source channel s to device channel d sit at [s + src * d];
    // only the front left (0) and right (1) speakers are fed.
    std::vector<float> matrix(static_cast<size_t>(src) * dst, 0.0f);
    if (src == 1 || voice.spatial) {
        // A point, at equal power. A spatial voice with more channels folds
        // them into it, each an equal share.
        float left = 0.0f, right = 0.0f;
        EqualPower(voice.pan, left, right);
        const float share = 1.0f / static_cast<float>(src);
        for (UINT32 s = 0; s < src; ++s) {
            matrix[s]       = left * share;
            matrix[s + src] = right * share;
        }
    } else {
        // Stereo, balanced: passed straight through at the centre.
        matrix[0]       = std::min(1.0f, 1.0f - voice.pan);
        matrix[1 + src] = std::min(1.0f, 1.0f + voice.pan);
    }
    (void)voice.xvoice->SetOutputMatrix(masterVoice_, src, dst, matrix.data(), operationSet);
}

void JustAudioEnginePlayer::ApplyRate(AudioVoice& voice, UINT32 operationSet) {
    if (!voice.xvoice) return;
    // Pitch and speed both resample: the rate is their product.
    const float ratio = std::clamp(voice.pitch * voice.speed,
                                   XAUDIO2_MIN_FREQ_RATIO, kMaxFrequencyRatio);
    (void)voice.xvoice->SetFrequencyRatio(ratio, operationSet);
}

void JustAudioEnginePlayer::ApplyLowPass(AudioVoice& voice, float hz, UINT32 operationSet) {
    if (!voice.xvoice || !voice.spatial) return;
    // A one-pole filter at its largest coefficient passes everything
    // through: an open filter costs the sound nothing.
    float coefficient = XAUDIO2_MAX_FILTER_FREQUENCY;
    const float rate = static_cast<float>(voice.sampleRate);
    if (hz > 0.0f && hz < 20000.0f && hz < rate / 2.0f) {
        // XAudio2CutoffFrequencyToOnePoleCoefficient.
        const float t = 1.0f - 2.0f * hz / rate;
        coefficient = std::clamp(1.0f - t * t, 0.0f, XAUDIO2_MAX_FILTER_FREQUENCY);
    }
    XAUDIO2_FILTER_PARAMETERS filter{LowPassOnePoleFilter, coefficient, 1.0f};
    (void)voice.xvoice->SetFilterParameters(&filter, operationSet);
}

// ─── Effects ─────────────────────────────────────────────────────────────────

void JustAudioEnginePlayer::SetEffects(const std::string& voiceId, const std::vector<EffectSpec>& effects) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = voices_.find(voiceId);
    if (it == voices_.end() || !it->second->xvoice) return;
    AudioVoice& voice = *it->second;

    // Built twice at most: once with every effect, and once without the
    // reverbs if the device refuses them (it takes 20-48 kHz, 1 or 2
    // channels).
    for (int attempt = 0; attempt < 2; ++attempt) {
        const bool withReverb = attempt == 0;
        std::vector<XAUDIO2_EFFECT_DESCRIPTOR> chain;
        std::vector<std::pair<UINT32, XAUDIO2FX_REVERB_PARAMETERS>> reverbs;
        bool hadReverb = false;
        for (const EffectSpec& effect : effects) {
            IUnknown* apo = nullptr;
            const auto& p = effect.params;
            if (effect.type == "reverb") {
                hadReverb = true;
                if (!withReverb || FAILED(XAudio2CreateReverb(&apo))) continue;
                // A small room, a medium one or a hall, by roomSize; then
                // its length, its highs and how much of it is heard.
                static const XAUDIO2FX_REVERB_I3DL2_PARAMETERS kRooms[3] = {
                    XAUDIO2FX_I3DL2_PRESET_SMALLROOM,
                    XAUDIO2FX_I3DL2_PRESET_MEDIUMROOM,
                    XAUDIO2FX_I3DL2_PRESET_LARGEHALL,
                };
                const double room = std::clamp(Param(p, "roomSize", 0.5), 0.0, 1.0);
                XAUDIO2FX_REVERB_PARAMETERS native{};
                ReverbConvertI3DL2ToNative(&kRooms[room < 0.34 ? 0 : room < 0.67 ? 1 : 2], &native);
                native.DecayTime  = static_cast<float>(0.5 + room * 2.5);
                native.WetDryMix  = static_cast<float>(std::clamp(Param(p, "wetLevel", 0.33), 0.0, 1.0) * 100.0);
                native.HighEQGain = static_cast<BYTE>(std::lround(8.0 * (1.0 - std::clamp(Param(p, "damping", 0.5), 0.0, 1.0))));
                reverbs.emplace_back(static_cast<UINT32>(chain.size()), native);
            } else if (effect.type == "lowpass" || effect.type == "highpass" || effect.type == "eq") {
                const auto kind = effect.type == "lowpass" ? BiquadXapo::Kind::kLowPass
                                : effect.type == "highpass" ? BiquadXapo::Kind::kHighPass
                                : BiquadXapo::Kind::kPeaking;
                apo = static_cast<IXAPO*>(new BiquadXapo(
                    kind,
                    static_cast<float>(Param(p, "frequency", 1000.0)),
                    static_cast<float>(Param(p, "q", effect.type == "eq" ? 1.0 : 0.7071)),
                    static_cast<float>(Param(p, "gain", 0.0))));
            } else {
                continue;
            }
            chain.push_back({apo, TRUE, voice.channels});
        }

        XAUDIO2_EFFECT_CHAIN effectChain{static_cast<UINT32>(chain.size()), chain.data()};
        const HRESULT hr = voice.xvoice->SetEffectChain(chain.empty() ? nullptr : &effectChain);
        // The chain holds its own references now.
        for (auto& d : chain) d.pEffect->Release();
        if (SUCCEEDED(hr)) {
            for (auto& [index, params] : reverbs)
                (void)voice.xvoice->SetEffectParameters(index, &params, sizeof(params));
            return;
        }
        OutputDebugStringA(("[JustAudio] " + HrText("SetEffectChain", hr) + "\n").c_str());
        if (!hadReverb) break;
    }
    (void)voice.xvoice->SetEffectChain(nullptr);
}

// ─── Events ──────────────────────────────────────────────────────────────────

std::map<std::string, int> JustAudioEnginePlayer::DebugCounts() {
    std::lock_guard<std::mutex> lock(mutex_);
    return {
        {"sources", static_cast<int>(sources_.size())},
        {"sourceData", AudioSource::liveCount.load()},
        {"voices", static_cast<int>(voices_.size())},
    };
}

bool JustAudioEnginePlayer::DebugVoice(const std::string& voiceId, float& volume, bool& fading) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = voices_.find(voiceId);
    if (it == voices_.end()) return false;
    volume = it->second->volume;
    fading = it->second->fading;
    return true;
}

void JustAudioEnginePlayer::SetEventSink(
    std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink) {
    std::lock_guard<std::mutex> lock(mutex_);
    eventSink_ = std::move(sink);
}

void JustAudioEnginePlayer::Post() {
    if (!notifyView_) return;
    // The top-level window the view sits in now: the runner puts the view
    // in it only after the plugins are registered.
    HWND window = GetAncestor(notifyView_, GA_ROOT);
    if (window) (void)PostMessageW(window, notifyMessage_, 0, 0);
}

void JustAudioEnginePlayer::EmitVoiceEnded(const std::string& voiceId) {
    // On the XAudio2 audio thread: queue it, and have the platform thread
    // send it now (not at the next call from Dart, which may be long).
    {
        std::lock_guard<std::mutex> lock(pendingMutex_);
        pendingEnded_.push_back(voiceId);
    }
    Post();
}

void JustAudioEnginePlayer::DrainPendingEvents() {
    std::vector<std::string> ended;
    std::vector<LoadResult> loaded;
    bool started = false, startOk = false;
    {
        std::lock_guard<std::mutex> lock(pendingMutex_);
        std::swap(ended, pendingEnded_);
        std::swap(loaded, pendingLoads_);
        started = startDone_;
        startOk = startOk_;
        startDone_ = false;
    }
    if (started && initDone_) {
        InitDone done = std::move(initDone_);
        initDone_ = nullptr;
        done(startOk);
    }
    for (LoadResult& result : loaded) {
        if (result.done) result.done(result.id, result.error);
    }
    if (ended.empty()) return;
    std::lock_guard<std::mutex> lock(mutex_);
    for (const auto& voiceId : ended) {
        auto it = voices_.find(voiceId);
        if (it == voices_.end()) continue;   // stopped meanwhile: no event
        if (it->second->xvoice) {
            it->second->xvoice->Stop();
            it->second->xvoice->DestroyVoice();
            it->second->xvoice = nullptr;
        }
        voices_.erase(it);
        callbacks_.erase(voiceId);
        if (eventSink_) {
            flutter::EncodableMap payload;
            payload[flutter::EncodableValue("type")]    = flutter::EncodableValue("voiceEnded");
            payload[flutter::EncodableValue("voiceId")] = flutter::EncodableValue(voiceId);
            eventSink_->Success(flutter::EncodableValue(payload));
        }
    }
}

// ─── JustAudioEnginePlugin ───────────────────────────────────────────────────

void JustAudioEnginePlugin::RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar) {
    auto plugin = std::make_unique<JustAudioEnginePlugin>(registrar);
    registrar->AddPlugin(std::move(plugin));
}

JustAudioEnginePlugin::JustAudioEnginePlugin(flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar), player_(std::make_unique<JustAudioEnginePlayer>())
{
    method_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        registrar->messenger(),
        "com.justunknown.justaudioengine/methods",
        &flutter::StandardMethodCodec::GetInstance());

    event_channel_ = std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
        registrar->messenger(),
        "com.justunknown.justaudioengine/events",
        &flutter::StandardMethodCodec::GetInstance());

    auto handler = std::make_unique<
        flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
        [this](const flutter::EncodableValue*, std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&& sink) {
            player_->SetEventSink(std::move(sink));
            return nullptr;
        },
        [this](const flutter::EncodableValue*) {
            player_->SetEventSink(nullptr);
            return nullptr;
        });
    event_channel_->SetStreamHandler(std::move(handler));

    method_channel_->SetMethodCallHandler(
        [plugin = this](const auto& call, auto result) {
            plugin->HandleMethodCall(call, std::move(result));
        });

    // Voice-ended events and finished loads are announced to the app's
    // top-level window, and sent from its message loop, on the platform
    // thread, at once. Without a view (a headless engine), they wait for
    // the next call from Dart.
    const UINT message = RegisterWindowMessageW(L"just_audio_engine.pending");
    flutter::FlutterView* view = registrar->GetView();
    HWND viewWindow = view ? view->GetNativeWindow() : nullptr;
    if (viewWindow && message) {
        windowProcId_ = registrar->RegisterTopLevelWindowProcDelegate(
            [this, message](HWND, UINT msg, WPARAM, LPARAM) -> std::optional<LRESULT> {
                if (msg != message) return std::nullopt;
                player_->DrainPendingEvents();
                return 0;
            });
        player_->SetNotifier(viewWindow, message);
    }
}

JustAudioEnginePlugin::~JustAudioEnginePlugin() {
    if (windowProcId_) registrar_->UnregisterTopLevelWindowProcDelegate(*windowProcId_);
    // The engine is going: loads still waiting are not answered.
    player_->Dispose(false);
}

void JustAudioEnginePlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result)
{
    // Anything still waiting goes first, in order.
    player_->DrainPendingEvents();

    const auto& name = call.method_name();
    const flutter::EncodableMap* args =
        std::get_if<flutter::EncodableMap>(call.arguments());
    const flutter::EncodableMap empty;
    if (!args) args = &empty;

    auto str = [&](const char* k) -> std::string {
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return {};
        const auto* v = std::get_if<std::string>(&it->second);
        return v ? *v : std::string{};
    };
    auto dbl = [&](const char* k, double def = 0.0) -> double {
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return def;
        if (const double* v = std::get_if<double>(&it->second)) return *v;
        if (const int32_t* v = std::get_if<int32_t>(&it->second)) return *v;
        return def;
    };
    auto bln = [&](const char* k, bool def = false) -> bool {
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return def;
        if (const bool* v = std::get_if<bool>(&it->second)) return *v;
        return def;
    };
    auto itg = [&](const char* k, int def = 0) -> int {
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return def;
        if (const int32_t* v = std::get_if<int32_t>(&it->second)) return *v;
        if (const int64_t* v = std::get_if<int64_t>(&it->second)) return static_cast<int>(*v);
        return def;
    };
    // A list of ids; anything not a string stays in place as "" (no voice),
    // so the values that go with the ids after it still line up.
    auto strs = [&](const char* k) -> std::vector<std::string> {
        std::vector<std::string> out;
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return out;
        if (const auto* list = std::get_if<flutter::EncodableList>(&it->second)) {
            out.reserve(list->size());
            for (const auto& v : *list) {
                const auto* s = std::get_if<std::string>(&v);
                out.push_back(s ? *s : std::string{});
            }
        }
        return out;
    };
    // A Float64List arrives as a vector of doubles; a plain list is taken too.
    auto dbls = [&](const char* k) -> std::vector<double> {
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return {};
        if (const auto* v = std::get_if<std::vector<double>>(&it->second)) return *v;
        std::vector<double> out;
        if (const auto* list = std::get_if<flutter::EncodableList>(&it->second)) {
            out.reserve(list->size());
            for (const auto& v : *list) {
                const double* d = std::get_if<double>(&v);
                out.push_back(d ? *d : 0.0);
            }
        }
        return out;
    };
    const flutter::EncodableValue none;

    if (name == "initialize") {
        // Answered later, on the platform thread, once the device is open.
        std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>> pending(std::move(result));
        player_->InitializeAsync([pending](bool ok) { pending->Success(flutter::EncodableValue(ok)); });
    } else if (name == "dispose") {
        player_->Dispose(); result->Success(none);
    } else if (name == "loadSource") {
        // Answered later, on the platform thread, once it has loaded.
        std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>> pending(std::move(result));
        const std::string path = str("path");
        player_->LoadSource(path, bln("stream"),
            [this, pending, path](const std::string& id, const std::string& error) {
                if (id.empty()) {
                    pending->Error("LOAD_FAILED",
                        "Failed to load: " + path + " — " + (error.empty() ? "(no detail)" : error));
                    return;
                }
                flutter::EncodableMap res;
                res[flutter::EncodableValue("sourceId")] = flutter::EncodableValue(id);
                res[flutter::EncodableValue("bytes")] =
                    flutter::EncodableValue(static_cast<int64_t>(player_->SourceBytes(id)));
                pending->Success(flutter::EncodableValue(res));
            });
    } else if (name == "disposeSource") {
        player_->DisposeSource(str("sourceId")); result->Success(none);
    } else if (name == "play") {
        std::string id = player_->PlayVoice(str("sourceId"),
            (float)dbl("volume", 1.0), bln("loop"), (float)dbl("pan"),
            (float)dbl("pitch", 1.0), (float)dbl("speed", 1.0),
            bln("spatial"), (float)dbl("lowPass"));
        flutter::EncodableMap res;
        res[flutter::EncodableValue("voiceId")] =
            id.empty() ? flutter::EncodableValue() : flutter::EncodableValue(id);
        result->Success(flutter::EncodableValue(res));
    } else if (name == "stop")   { player_->StopVoice(str("voiceId"));   result->Success(none);
    } else if (name == "pause")  { player_->PauseVoice(str("voiceId"));  result->Success(none);
    } else if (name == "resume") { player_->ResumeVoice(str("voiceId")); result->Success(none);
    } else if (name == "setVolume")   { player_->SetVoiceVolume(str("voiceId"), (float)dbl("volume", 1.0));  result->Success(none);
    } else if (name == "setLoop")     { player_->SetVoiceLoop(str("voiceId"), bln("loop"));                  result->Success(none);
    } else if (name == "setPan")      { player_->SetVoicePan(str("voiceId"), (float)dbl("pan"));             result->Success(none);
    } else if (name == "setPitch")    { player_->SetVoicePitch(str("voiceId"), (float)dbl("pitch", 1.0));    result->Success(none);
    } else if (name == "setSpeed")    { player_->SetVoiceSpeed(str("voiceId"), (float)dbl("speed", 1.0));    result->Success(none);
    } else if (name == "isVoiceActive") {
        flutter::EncodableMap res;
        res[flutter::EncodableValue("active")] =
            flutter::EncodableValue(player_->IsVoiceActive(str("voiceId")));
        result->Success(flutter::EncodableValue(res));
    } else if (name == "setProtected")  { player_->SetVoiceProtected(str("voiceId"), bln("protect"));   result->Success(none);
    } else if (name == "fadeVolume")    { player_->FadeVoiceVolume(str("voiceId"), (float)dbl("target"), itg("durationMs", 1000)); result->Success(none);
    } else if (name == "cancelFade")    { player_->CancelVoiceFade(str("voiceId")); result->Success(none);
    } else if (name == "setGlobalVolume") { player_->SetGlobalVolume((float)dbl("volume", 1.0)); result->Success(none);
    } else if (name == "setVoiceMixes") { player_->SetVoiceMixes(strs("ids"), dbls("values")); result->Success(none);
    } else if (name == "setVolumes")    { player_->SetVolumes(strs("ids"), dbls("values"));    result->Success(none);
    } else if (name == "stopMany")      { player_->StopVoices(strs("ids"));                    result->Success(none);
    } else if (name == "setEffects") {
        // [{type, params: {name: number}}, ...], in order.
        std::vector<EffectSpec> effects;
        auto eit = args->find(flutter::EncodableValue("effects"));
        if (eit != args->end()) {
            if (const auto* list = std::get_if<flutter::EncodableList>(&eit->second)) {
                for (const auto& item : *list) {
                    const auto* map = std::get_if<flutter::EncodableMap>(&item);
                    if (!map) continue;
                    EffectSpec spec;
                    if (auto t = map->find(flutter::EncodableValue("type")); t != map->end()) {
                        if (const auto* s = std::get_if<std::string>(&t->second)) spec.type = *s;
                    }
                    if (auto pm = map->find(flutter::EncodableValue("params")); pm != map->end()) {
                        if (const auto* params = std::get_if<flutter::EncodableMap>(&pm->second)) {
                            for (const auto& [k, v] : *params) {
                                const auto* key = std::get_if<std::string>(&k);
                                if (!key) continue;
                                if (const double* d = std::get_if<double>(&v)) spec.params[*key] = *d;
                                else if (const int32_t* n = std::get_if<int32_t>(&v)) spec.params[*key] = *n;
                            }
                        }
                    }
                    effects.push_back(std::move(spec));
                }
            }
        }
        player_->SetEffects(str("voiceId"), effects);
        result->Success(none);
    } else if (name == "debugCounts") {
        flutter::EncodableMap res;
        for (const auto& [key, count] : player_->DebugCounts())
            res[flutter::EncodableValue(key)] = flutter::EncodableValue(count);
        result->Success(flutter::EncodableValue(res));
    } else if (name == "debugVoice") {
        float volume = 0.0f;
        bool fading = false;
        if (!player_->DebugVoice(str("voiceId"), volume, fading)) {
            result->Success(none);
            return;
        }
        flutter::EncodableMap res;
        res[flutter::EncodableValue("volume")] = flutter::EncodableValue(static_cast<double>(volume));
        res[flutter::EncodableValue("fading")] = flutter::EncodableValue(fading ? 1.0 : 0.0);
        result->Success(flutter::EncodableValue(res));
    } else {
        result->NotImplemented();
    }
}

}  // namespace just_audio_engine

extern "C" __declspec(dllexport) void JustAudioEnginePluginRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
    just_audio_engine::JustAudioEnginePlugin::RegisterWithRegistrar(
        flutter::PluginRegistrarManager::GetInstance()
            ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
