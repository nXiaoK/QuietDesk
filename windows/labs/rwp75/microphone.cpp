#include "lab.h"
#include <initguid.h>
#include <audioclient.h>
#include <functiondiscoverykeys_devpkey.h>
#include <mmdeviceapi.h>
#include <wrl/client.h>
#include <cmath>
#include <cwchar>

using Microsoft::WRL::ComPtr;

namespace {
constexpr unsigned sampleRate = 48000;
constexpr unsigned toneFrequency = 440;
constexpr double twoPi = 6.283185307179586;

struct Property {
    PROPVARIANT value{};
    ~Property() { PropVariantClear(&value); }
};

bool isCableInput(IMMDevice* device) {
    ComPtr<IPropertyStore> properties;
    Property adapter;
    Property description;
    return SUCCEEDED(device->OpenPropertyStore(STGM_READ, &properties))
        && SUCCEEDED(properties->GetValue(PKEY_DeviceInterface_FriendlyName, &adapter.value))
        && adapter.value.vt == VT_LPWSTR
        && std::wcscmp(adapter.value.pwszVal, L"VB-Audio Virtual Cable") == 0
        && SUCCEEDED(properties->GetValue(PKEY_Device_DeviceDesc, &description.value))
        && description.value.vt == VT_LPWSTR
        && std::wcscmp(description.value.pwszVal, L"CABLE Input") == 0;
}

void listCableInputs(IMMDeviceEnumerator* enumerator) {
    ComPtr<IMMDeviceCollection> devices;
    check(enumerator->EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, &devices), L"Enumerate audio outputs");
    UINT count = 0;
    check(devices->GetCount(&count), L"Count audio outputs");
    bool found = false;
    for (UINT index = 0; index < count; ++index) {
        ComPtr<IMMDevice> device;
        check(devices->Item(index, &device), L"Read endpoint");
        if (isCableInput(device.Get())) {
            LPWSTR id = nullptr;
            check(device->GetId(&id), L"Get VB-CABLE endpoint ID");
            std::wprintf(L"CABLE Input %ls\n", id);
            CoTaskMemFree(id);
            found = true;
        }
    }
    if (!found) std::wprintf(L"No active VB-CABLE Input found.\n");
}

struct RenderStream {
    ComPtr<IAudioClient> client;
    bool started = false;

    HRESULT stop() {
        started = false;
        const HRESULT stopped = client->Stop();
        const HRESULT reset = client->Reset();
        return FAILED(stopped) ? stopped : reset;
    }

    ~RenderStream() {
        if (started) stop();
    }
};

void playTone(IMMDevice* device) {
    RenderStream stream;
    check(device->Activate(__uuidof(IAudioClient), CLSCTX_INPROC_SERVER, nullptr, &stream.client), L"Open selected VB-CABLE Input");
    WAVEFORMATEX format{WAVE_FORMAT_PCM, 1, sampleRate, sampleRate * 2, 2, 16, 0};
    check(stream.client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
        AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, 400000, 0, &format, nullptr), L"Initialize WASAPI render");

    ComPtr<IAudioRenderClient> render;
    check(stream.client->GetService(IID_PPV_ARGS(&render)), L"Get WASAPI render service");
    UINT32 capacity = 0;
    check(stream.client->GetBufferSize(&capacity), L"Get WASAPI buffer size");
    check(stream.client->Start(), L"Start synthetic microphone feed");
    stream.started = true;
    std::wprintf(L"Synthetic microphone tone active. Press Enter to stop, or wait 60 seconds.\n");
    const ULONGLONG deadline = GetTickCount64() + 60000;
    unsigned phase = 0;
    while (labActive(deadline)) {
        UINT32 padded = 0;
        check(stream.client->GetCurrentPadding(&padded), L"Check VB-CABLE stream");
        const UINT32 frames = capacity - padded;
        if (frames) {
            BYTE* buffer = nullptr;
            check(render->GetBuffer(frames, &buffer), L"Get tone buffer");
            auto* pcm = reinterpret_cast<short*>(buffer);
            for (UINT32 frame = 0; frame < frames; ++frame) {
                pcm[frame] = static_cast<short>(4000 * std::sin(twoPi * phase / sampleRate));
                phase = (phase + toneFrequency) % sampleRate;
            }
            check(render->ReleaseBuffer(frames, 0), L"Submit tone buffer");
        }
        Sleep(5);
    }
    check(stream.stop(), L"Stop and flush the audio client");
    std::wprintf(L"Synthetic microphone feed stopped.\n");
}
}

int wmain(int argc, wchar_t* argv[]) {
    if (argc != 2) {
        std::fwprintf(stderr, L"Usage: microphone.exe --list | <CABLE Input endpoint ID>\n");
        return EXIT_FAILURE;
    }
    return labMain([&] {
        ComPtr<IMMDeviceEnumerator> enumerator;
        check(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&enumerator)),
            L"Create Windows audio endpoint enumerator");
        if (std::wcscmp(argv[1], L"--list") == 0) {
            listCableInputs(enumerator.Get());
            return;
        }
        ComPtr<IMMDevice> device;
        check(enumerator->GetDevice(argv[1], &device), L"Get explicitly selected endpoint");
        ComPtr<IMMEndpoint> endpoint;
        check(device.As(&endpoint), L"Read endpoint direction");
        EDataFlow direction{};
        check(endpoint->GetDataFlow(&direction), L"Get endpoint direction");
        check(direction == eRender && isCableInput(device.Get()) ? S_OK : E_INVALIDARG, L"Require VB-CABLE Input render endpoint");
        if (confirm(L"Send a synthetic tone to the selected VB-CABLE Input?")) {
            Lease lease(L"Local\\QuietDeskRwp75SyntheticMicrophone");
            playTone(device.Get());
        }
    });
}
