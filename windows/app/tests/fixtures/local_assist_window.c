#include <windows.h>
#include <wchar.h>

static LRESULT CALLBACK fixture_window(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_DESTROY) {
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(window, message, wparam, lparam);
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE previous, PWSTR arguments, int show) {
    if (*arguments) return 1;
    const wchar_t *class_name = L"QuietDeskLocalAppFixture";
    WNDCLASSW type = { .lpfnWndProc = fixture_window, .hInstance = instance, .lpszClassName = class_name };
    if (!RegisterClassW(&type)) return 2;
    wchar_t title[80];
    swprintf(title, 80, L"Synthetic QuietDesk local app %lu", GetCurrentProcessId());
    HWND window = CreateWindowW(class_name, title, WS_OVERLAPPEDWINDOW, 10, 10, 300, 160, NULL, NULL, instance, NULL);
    if (!window) return 3;
    ShowWindow(window, SW_SHOW);
    MSG message;
    while (GetMessageW(&message, NULL, 0, 0) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    return 0;
}
