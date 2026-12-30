#include "lab.h"
#include <initguid.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfvirtualcamera.h>
#include <wrl/client.h>
#include <memory>
#include <string>

using Microsoft::WRL::ComPtr;

namespace {
constexpr wchar_t cameraName[] = L"QuietDesk RWP-75 Synthetic Camera";
// CLSID and activation attribute from Microsoft's Windows-Camera sample.
constexpr wchar_t sourceClass[] = L"{7B89B92E-FE71-42D0-8A41-E137D06EA184}";
constexpr GUID sourceKind{0xc7f7c57b, 0xdf30, 0x41d0, {0xaf, 0xfc, 0x15, 0x20, 0x1c, 0xdf, 0x92, 0x0d}};
constexpr UINT32 synthetic = 0;

struct MediaFoundation {
    MediaFoundation() { check(MFStartup(MF_VERSION, MFSTARTUP_FULL), L"Start Media Foundation"); }
    ~MediaFoundation() { MFShutdown(); }
};

struct CameraApi {
    HMODULE library = LoadLibraryExW(L"mfsensorgroup.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    ~CameraApi() {
        if (library) FreeLibrary(library);
    }

    auto createFunction() const {
        check(library ? S_OK : HRESULT_FROM_WIN32(ERROR_MOD_NOT_FOUND), L"Load Windows virtual camera library");
        const auto function = GetProcAddress(library, "MFCreateVirtualCamera");
        check(function ? S_OK : HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND), L"Find Windows 11 virtual camera API");
        return reinterpret_cast<decltype(&MFCreateVirtualCamera)>(function);
    }
};

struct Camera {
    ComPtr<IMFVirtualCamera> camera;
    bool registered = false;

    HRESULT close() {
        HRESULT removed = S_OK;
        if (registered) {
            removed = camera->Remove();
        }
        // Session lifetime also asks the OS to withdraw the device on shutdown.
        const HRESULT shutdown = camera->Shutdown();
        camera.Reset();
        return FAILED(removed) ? removed : shutdown;
    }

    ~Camera() {
        if (camera && FAILED(close())) {
            std::fwprintf(stderr, L"Camera teardown failed. Inspect the VM device list.\n");
        }
    }
};

std::wstring symbolicLink(IMFAttributes* attributes) {
    LPWSTR link = nullptr;
    const HRESULT result = attributes->GetAllocatedString(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &link, nullptr);
    std::unique_ptr<wchar_t, decltype(&CoTaskMemFree)> owned(link, CoTaskMemFree);
    check(result, L"Read camera symbolic link");
    return owned.get();
}

struct EnumeratedDevices {
    IMFActivate** devices = nullptr;
    UINT32 count = 0;

    ~EnumeratedDevices() {
        for (UINT32 index = 0; index < count; ++index) devices[index]->Release();
        CoTaskMemFree(devices);
    }
};

bool deviceListed(const std::wstring& targetLink) {
    ComPtr<IMFAttributes> filter;
    check(MFCreateAttributes(&filter, 1), L"Create camera enumeration filter");
    check(filter->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID),
        L"Select Windows video capture category");
    EnumeratedDevices matches;
    check(MFEnumDeviceSources(filter.Get(), &matches.devices, &matches.count), L"Enumerate video capture interfaces");
    for (UINT32 index = 0; index < matches.count; ++index) {
        // Inspect device identity only. The consumer selects the camera separately.
        if (symbolicLink(matches.devices[index]) == targetLink) return true;
    }
    return false;
}

void awaitDevice(const std::wstring& targetLink, bool present) {
    const ULONGLONG deadline = GetTickCount64() + 3000;
    do {
        if (deviceListed(targetLink) == present) return;
        Sleep(100);
    } while (GetTickCount64() < deadline);
    check(HRESULT_FROM_WIN32(ERROR_TIMEOUT), present ? L"Wait for lab camera enumeration" : L"Wait for lab camera withdrawal");
}

void runCamera() {
    Lease lease(L"Local\\QuietDeskRwp75SyntheticCamera");
    MediaFoundation media;
    const CameraApi api;
    const auto createCamera = api.createFunction();
    Camera session;
    check(createCamera(MFVirtualCameraType_SoftwareCameraSource, MFVirtualCameraLifetime_Session,
        MFVirtualCameraAccess_CurrentUser, cameraName, sourceClass, nullptr, 0, &session.camera),
        L"Create current-user Windows virtual camera");
    check(session.camera->SetUINT32(sourceKind, synthetic), L"Select the Microsoft sample's synthetic source");
    check(session.camera->Start(nullptr), L"Register synthetic camera through Windows");
    session.registered = true;
    const ULONGLONG deadline = GetTickCount64() + 60000;
    std::wprintf(L"Synthetic camera registered. Press Enter to stop, or wait 60 seconds.\n");
    const auto link = symbolicLink(session.camera.Get());
    awaitDevice(link, true);
    std::wprintf(L"Windows lists %ls. Select it in the guest application.\n", cameraName);
    while (labActive(deadline)) Sleep(30);
    check(session.close(), L"Remove and shut down the virtual camera");
    awaitDevice(link, false);
    std::wprintf(L"Synthetic camera removed from the Windows list.\n");
}
}

int wmain(int argc, wchar_t*[]) {
    if (argc != 1) return EXIT_FAILURE;
    return labMain([] {
        if (confirm(L"Publish the Microsoft sample's synthetic camera for this user?")) runCamera();
    });
}
