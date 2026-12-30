#pragma once

#include <windows.h>
#include <conio.h>
#include <cstdio>
#include <cstdlib>
#include <cwchar>

struct LabError {
    const wchar_t* operation;
    HRESULT result;
};

inline void check(HRESULT result, const wchar_t* operation) {
    if (FAILED(result)) {
        throw LabError{operation, result};
    }
}

struct Apartment {
    Apartment() { check(CoInitializeEx(nullptr, COINIT_MULTITHREADED), L"CoInitializeEx"); }
    ~Apartment() { CoUninitialize(); }
};

struct Lease {
    explicit Lease(const wchar_t* name) {
        handle = CreateMutexW(nullptr, TRUE, name);
        const DWORD error = GetLastError();
        if (!handle || error == ERROR_ALREADY_EXISTS) {
            if (handle) CloseHandle(handle);
            check(HRESULT_FROM_WIN32(error), L"Acquire the per-device lab lease");
        }
    }
    ~Lease() { CloseHandle(handle); }

    Lease(const Lease&) = delete;
    Lease& operator=(const Lease&) = delete;

private:
    HANDLE handle;
};

inline bool confirm(const wchar_t* question) {
    DWORD mode;
    check(GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode)
              ? S_OK : HRESULT_FROM_WIN32(GetLastError()), L"Open an interactive console");
    std::wprintf(L"%ls [y/N] ", question);
    std::fflush(stdout);
    wchar_t answer[4]{};
    return std::fgetws(answer, 4, stdin) && (answer[0] == L'y' || answer[0] == L'Y') && answer[1] == L'\n';
}

inline bool labActive(ULONGLONG deadline) {
    return GetTickCount64() < deadline && (!_kbhit() || _getwch() != L'\r');
}

template <typename Run>
int labMain(Run run) {
    try {
        Apartment apartment;
        run();
        return EXIT_SUCCESS;
    } catch (const LabError& error) {
        std::fwprintf(stderr, L"%ls failed (0x%08lX)\n", error.operation, static_cast<unsigned long>(error.result));
        return EXIT_FAILURE;
    }
}
