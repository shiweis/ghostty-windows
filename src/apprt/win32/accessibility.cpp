// The COM side of the UI Automation provider for a terminal pane. What the
// text is and how to move through it is in Accessibility.zig, which the
// ghostty_accessibility_* functions below belong to.
//
// UI Automation calls a provider on its own threads, not on the thread of the
// window, because get_ProviderOptions does not ask for COM threading. Events
// go out from the thread pool. So no window procedure ever waits for a client:
// clients that marshal into the UI thread while it changes the focus deadlock
// it (see WM_GETOBJECT in App.surfaceWndProc).
#include <windows.h>
#include <uiautomation.h>
#include <new>

// Offsets into the text, in a list that Accessibility.zig keeps up to date
// while the text changes.
struct TextPosition {
    size_t start, end;
    TextPosition *previous, *next;
};
enum class RangeKind : int { document, selection, caret };

extern "C" {
void ghostty_accessibility_destroy(void *state);
void ghostty_accessibility_check(void *state);
BSTR ghostty_accessibility_name(void *state);
BOOL ghostty_accessibility_focused(void *state);
HRESULT ghostty_accessibility_range(void *state, TextPosition *range, RangeKind kind);
HRESULT ghostty_accessibility_range_from_point(void *state, TextPosition *range, double x, double y);
void ghostty_accessibility_range_clone(void *state, TextPosition *range, const TextPosition *from);
void ghostty_accessibility_range_remove(void *state, TextPosition *range);
HRESULT ghostty_accessibility_range_compare(void *state, const TextPosition *a, int a_end, const TextPosition *b, int b_end, int *result);
HRESULT ghostty_accessibility_range_expand(void *state, TextPosition *range, int unit);
HRESULT ghostty_accessibility_range_move(void *state, TextPosition *range, int unit, int count, int *moved);
HRESULT ghostty_accessibility_range_move_endpoint(void *state, TextPosition *range, int end, int unit, int count, int *moved);
HRESULT ghostty_accessibility_range_set_endpoint(void *state, TextPosition *range, int end, const TextPosition *from, int from_end);
HRESULT ghostty_accessibility_range_text(void *state, const TextPosition *range, int max, BSTR *text);
HRESULT ghostty_accessibility_range_find(void *state, const TextPosition *range, const wchar_t *text, size_t length, BOOL backward, BOOL ignore_case, TextPosition *found);
HRESULT ghostty_accessibility_range_rects(void *state, const TextPosition *range, SAFEARRAY **rects);
}

namespace {

// Loaded on the first request of a client, so that a start without one does
// not pay for it. UiaRaiseNotificationEvent needs Windows 10 1709.
struct Api {
    decltype(&UiaReturnRawElementProvider) return_provider;
    decltype(&UiaHostProviderFromHwnd) host_provider;
    decltype(&UiaRaiseAutomationEvent) raise_event;
    decltype(&UiaRaiseNotificationEvent) raise_notification;
    decltype(&UiaDisconnectProvider) disconnect;
    decltype(&UiaClientsAreListening) clients_listening;
    decltype(&UiaGetReservedNotSupportedValue) not_supported;
} api;

// Called on the UI thread, before the first provider exists.
bool load_api() {
    if (api.return_provider) return true;
    HMODULE dll = LoadLibraryExW(L"uiautomationcore.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) return false;
    auto load = [dll](auto &function, const char *name) {
        function = reinterpret_cast<std::remove_reference_t<decltype(function)>>(
            reinterpret_cast<void *>(GetProcAddress(dll, name)));
        return function != nullptr;
    };
    Api found = {};
    load(found.raise_notification, "UiaRaiseNotificationEvent");
    if (!load(found.host_provider, "UiaHostProviderFromHwnd") ||
        !load(found.raise_event, "UiaRaiseAutomationEvent") ||
        !load(found.disconnect, "UiaDisconnectProvider") ||
        !load(found.clients_listening, "UiaClientsAreListening") ||
        !load(found.not_supported, "UiaGetReservedNotSupportedValue") ||
        !load(found.return_provider, "UiaReturnRawElementProvider")) return false;
    api = found;
    return true;
}

struct ComApartment {
    HRESULT result = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~ComApartment() { if (SUCCEEDED(result)) CoUninitialize(); }
};

// A vector of one range, or an empty one without a range.
HRESULT range_array(ITextRangeProvider *range, SAFEARRAY **result) {
    *result = SafeArrayCreateVector(VT_UNKNOWN, 0, range ? 1 : 0);
    if (!*result) return E_OUTOFMEMORY;
    LONG index = 0;
    HRESULT hr = range ? SafeArrayPutElement(*result, &index, range) : S_OK;
    if (FAILED(hr)) {
        SafeArrayDestroy(*result);
        *result = nullptr;
    }
    return hr;
}

class Provider final : public IRawElementProviderSimple, public ITextProvider2 {
public:
    Provider(void *state, HWND hwnd) : state(state), hwnd(hwnd) {}

    // The UI thread and the renderer thread use the timer, so it must not
    // be created on demand.
    bool init() {
        timer = CreateThreadpoolTimer(check, this, nullptr);
        return timer != nullptr;
    }

    void *const state;

    IFACEMETHODIMP QueryInterface(REFIID iid, void **result) override {
        if (!result) return E_INVALIDARG;
        if (iid == __uuidof(IUnknown) || iid == __uuidof(IRawElementProviderSimple))
            *result = static_cast<IRawElementProviderSimple *>(this);
        else if (iid == __uuidof(ITextProvider) || iid == __uuidof(ITextProvider2))
            *result = static_cast<ITextProvider2 *>(this);
        else {
            *result = nullptr;
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }
    IFACEMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&references); }
    IFACEMETHODIMP_(ULONG) Release() override {
        const ULONG left = InterlockedDecrement(&references);
        if (left == 0) delete this;
        return left;
    }

    IFACEMETHODIMP get_ProviderOptions(ProviderOptions *result) override {
        if (!result) return E_INVALIDARG;
        *result = ProviderOptions_ServerSideProvider;
        return S_OK;
    }
    IFACEMETHODIMP GetPatternProvider(PATTERNID id, IUnknown **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        if (id != UIA_TextPatternId && id != UIA_TextPattern2Id) return S_OK;
        *result = static_cast<ITextProvider2 *>(this);
        AddRef();
        return S_OK;
    }
    // An empty result leaves the property to the host provider of the window.
    IFACEMETHODIMP GetPropertyValue(PROPERTYID id, VARIANT *result) override {
        if (!result) return E_INVALIDARG;
        VariantInit(result);
        switch (id) {
        case UIA_ControlTypePropertyId:
            result->vt = VT_I4;
            result->lVal = UIA_DocumentControlTypeId;
            break;
        case UIA_LocalizedControlTypePropertyId:
            result->bstrVal = SysAllocString(L"terminal");
            if (!result->bstrVal) return E_OUTOFMEMORY;
            result->vt = VT_BSTR;
            break;
        case UIA_NamePropertyId:
            result->bstrVal = ghostty_accessibility_name(state);
            if (!result->bstrVal) return E_OUTOFMEMORY;
            result->vt = VT_BSTR;
            break;
        case UIA_IsKeyboardFocusablePropertyId:
        case UIA_IsControlElementPropertyId:
        case UIA_IsContentElementPropertyId:
            result->vt = VT_BOOL;
            result->boolVal = VARIANT_TRUE;
            break;
        }
        return S_OK;
    }
    IFACEMETHODIMP get_HostRawElementProvider(IRawElementProviderSimple **result) override {
        if (!result) return E_INVALIDARG;
        return api.host_provider(hwnd, result);
    }

    IFACEMETHODIMP GetSelection(SAFEARRAY **result) override {
        return array_of(RangeKind::selection, result);
    }
    // The text is what the viewport shows, so all of it is visible.
    IFACEMETHODIMP GetVisibleRanges(SAFEARRAY **result) override {
        return array_of(RangeKind::document, result);
    }
    IFACEMETHODIMP RangeFromChild(IRawElementProviderSimple *, ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return E_INVALIDARG; // A terminal has no child elements.
    }
    IFACEMETHODIMP RangeFromPoint(UiaPoint point, ITextRangeProvider **result) override;
    IFACEMETHODIMP get_DocumentRange(ITextRangeProvider **result) override {
        return range_of(RangeKind::document, result);
    }
    IFACEMETHODIMP get_SupportedTextSelection(SupportedTextSelection *result) override {
        if (!result) return E_INVALIDARG;
        *result = SupportedTextSelection_Single;
        return S_OK;
    }
    IFACEMETHODIMP RangeFromAnnotation(IRawElementProviderSimple *, ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return E_INVALIDARG;
    }
    IFACEMETHODIMP GetCaretRange(BOOL *active, ITextRangeProvider **result) override {
        if (!active) return E_INVALIDARG;
        *active = ghostty_accessibility_focused(state);
        return range_of(RangeKind::caret, result);
    }

    // The callbacks hold a reference, since the pane can close before they run.
    void schedule_check(DWORD delay_ms) {
        AddRef();
        LARGE_INTEGER due;
        due.QuadPart = -static_cast<LONGLONG>(delay_ms) * 10000;
        FILETIME time = {due.LowPart, static_cast<DWORD>(due.HighPart)};
        SetThreadpoolTimer(timer, &time, 0, 0);
    }
    void submit(PTP_SIMPLE_CALLBACK callback) {
        AddRef();
        if (!TrySubmitThreadpoolCallback(callback, this, nullptr)) Release();
    }
    static void CALLBACK focus_changed(PTP_CALLBACK_INSTANCE, void *context) {
        auto *self = static_cast<Provider *>(context);
        {
            ComApartment apartment;
            // Focus can have moved on since.
            if (ghostty_accessibility_focused(self->state))
                api.raise_event(self, UIA_AutomationFocusChangedEventId);
        }
        self->Release();
    }
    static void CALLBACK disconnect(PTP_CALLBACK_INSTANCE, void *context) {
        auto *self = static_cast<Provider *>(context);
        {
            ComApartment apartment;
            api.disconnect(self);
        }
        self->Release();
    }

private:
    ~Provider() {
        if (timer) CloseThreadpoolTimer(timer);
        ghostty_accessibility_destroy(state);
    }
    static void CALLBACK check(PTP_CALLBACK_INSTANCE, void *context, PTP_TIMER) {
        auto *self = static_cast<Provider *>(context);
        {
            ComApartment apartment;
            ghostty_accessibility_check(self->state);
        }
        self->Release();
    }
    HRESULT range_of(RangeKind kind, ITextRangeProvider **result);
    HRESULT array_of(RangeKind kind, SAFEARRAY **result) {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        ITextRangeProvider *range = nullptr;
        HRESULT hr = range_of(kind, &range);
        if (FAILED(hr)) return hr;
        hr = range_array(range, result);
        range->Release();
        return hr;
    }

    LONG references = 1;
    const HWND hwnd;
    PTP_TIMER timer = nullptr;
};

// Identifies a TextRange among the ranges that clients pass back.
const GUID IID_GhosttyTextRange = {0x6f2b0a1e, 0x53c7, 0x4b1d, {0x9d, 0x5e, 0x20, 0x4c, 0x8e, 0x71, 0x3a, 0xb6}};

class TextRange final : public ITextRangeProvider {
public:
    explicit TextRange(Provider *provider) : provider(provider), state(provider->state) { provider->AddRef(); }

    TextPosition position = {};

    IFACEMETHODIMP QueryInterface(REFIID iid, void **result) override {
        if (!result) return E_INVALIDARG;
        if (iid != __uuidof(IUnknown) && iid != __uuidof(ITextRangeProvider) && iid != IID_GhosttyTextRange) {
            *result = nullptr;
            return E_NOINTERFACE;
        }
        *result = this;
        AddRef();
        return S_OK;
    }
    IFACEMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&references); }
    IFACEMETHODIMP_(ULONG) Release() override {
        const ULONG left = InterlockedDecrement(&references);
        if (left == 0) delete this;
        return left;
    }

    IFACEMETHODIMP Clone(ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        auto *range = new (std::nothrow) TextRange(provider);
        *result = range;
        if (!range) return E_OUTOFMEMORY;
        ghostty_accessibility_range_clone(state, &range->position, &position);
        return S_OK;
    }
    IFACEMETHODIMP Compare(ITextRangeProvider *range, BOOL *result) override {
        if (!result) return E_INVALIDARG;
        *result = FALSE;
        int start = 0, end = 0;
        HRESULT hr = CompareEndpoints(TextPatternRangeEndpoint_Start, range, TextPatternRangeEndpoint_Start, &start);
        if (SUCCEEDED(hr)) hr = CompareEndpoints(TextPatternRangeEndpoint_End, range, TextPatternRangeEndpoint_End, &end);
        if (SUCCEEDED(hr)) *result = start == 0 && end == 0;
        return hr;
    }
    IFACEMETHODIMP CompareEndpoints(TextPatternRangeEndpoint endpoint, ITextRangeProvider *range,
                                    TextPatternRangeEndpoint target, int *result) override {
        if (!result) return E_INVALIDARG;
        Own other(this, range);
        if (!other.range) return E_INVALIDARG;
        return ghostty_accessibility_range_compare(state, &position, endpoint, &other.range->position, target, result);
    }
    IFACEMETHODIMP ExpandToEnclosingUnit(TextUnit unit) override {
        return ghostty_accessibility_range_expand(state, &position, unit);
    }
    // Text attributes, such as colors, are not exposed.
    IFACEMETHODIMP FindAttribute(TEXTATTRIBUTEID, VARIANT, BOOL, ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP FindText(BSTR text, BOOL backward, BOOL ignore_case, ITextRangeProvider **result) override {
        if (!result || !text) return E_INVALIDARG;
        *result = nullptr;
        auto *range = new (std::nothrow) TextRange(provider);
        if (!range) return E_OUTOFMEMORY;
        const HRESULT hr = ghostty_accessibility_range_find(state, &position, text, SysStringLen(text),
                                                            backward, ignore_case, &range->position);
        if (hr == S_OK) *result = range;
        else range->Release();
        return FAILED(hr) ? hr : S_OK; // S_FALSE: not found.
    }
    IFACEMETHODIMP GetAttributeValue(TEXTATTRIBUTEID, VARIANT *result) override {
        if (!result) return E_INVALIDARG;
        VariantInit(result);
        const HRESULT hr = api.not_supported(&result->punkVal);
        if (SUCCEEDED(hr)) result->vt = VT_UNKNOWN;
        return hr;
    }
    IFACEMETHODIMP GetBoundingRectangles(SAFEARRAY **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return ghostty_accessibility_range_rects(state, &position, result);
    }
    IFACEMETHODIMP GetEnclosingElement(IRawElementProviderSimple **result) override {
        if (!result) return E_INVALIDARG;
        provider->AddRef();
        *result = provider;
        return S_OK;
    }
    IFACEMETHODIMP GetText(int max, BSTR *result) override {
        if (!result || max < -1) return E_INVALIDARG;
        *result = nullptr;
        return ghostty_accessibility_range_text(state, &position, max, result);
    }
    IFACEMETHODIMP Move(TextUnit unit, int count, int *result) override {
        if (!result) return E_INVALIDARG;
        return ghostty_accessibility_range_move(state, &position, unit, count, result);
    }
    IFACEMETHODIMP MoveEndpointByUnit(TextPatternRangeEndpoint endpoint, TextUnit unit, int count, int *result) override {
        if (!result) return E_INVALIDARG;
        return ghostty_accessibility_range_move_endpoint(state, &position, endpoint, unit, count, result);
    }
    IFACEMETHODIMP MoveEndpointByRange(TextPatternRangeEndpoint endpoint, ITextRangeProvider *range,
                                       TextPatternRangeEndpoint target) override {
        Own other(this, range);
        if (!other.range) return E_INVALIDARG;
        return ghostty_accessibility_range_set_endpoint(state, &position, endpoint, &other.range->position, target);
    }
    // Clients can read the selection but not change it.
    IFACEMETHODIMP Select() override { return UIA_E_NOTSUPPORTED; }
    IFACEMETHODIMP AddToSelection() override { return UIA_E_INVALIDOPERATION; }
    IFACEMETHODIMP RemoveFromSelection() override { return UIA_E_INVALIDOPERATION; }
    IFACEMETHODIMP ScrollIntoView(BOOL) override { return S_OK; } // All of the text is in view.
    IFACEMETHODIMP GetChildren(SAFEARRAY **result) override {
        if (!result) return E_INVALIDARG;
        return range_array(nullptr, result);
    }

private:
    ~TextRange() {
        ghostty_accessibility_range_remove(state, &position);
        provider->Release();
    }

    // Another range, if it is one of the same pane.
    struct Own {
        TextRange *range = nullptr;
        Own(TextRange *self, ITextRangeProvider *other) {
            void *found = nullptr;
            if (!other || FAILED(other->QueryInterface(IID_GhosttyTextRange, &found))) return;
            range = static_cast<TextRange *>(found);
            if (range->provider == self->provider) return;
            range->Release();
            range = nullptr;
        }
        ~Own() { if (range) range->Release(); }
    };

    LONG references = 1;
    Provider *const provider;
    void *const state;
};

HRESULT Provider::range_of(RangeKind kind, ITextRangeProvider **result) {
    if (!result) return E_INVALIDARG;
    *result = nullptr;
    auto *range = new (std::nothrow) TextRange(this);
    if (!range) return E_OUTOFMEMORY;
    const HRESULT hr = ghostty_accessibility_range(state, &range->position, kind);
    if (SUCCEEDED(hr)) *result = range;
    else range->Release();
    return hr;
}

HRESULT Provider::RangeFromPoint(UiaPoint point, ITextRangeProvider **result) {
    if (!result) return E_INVALIDARG;
    *result = nullptr;
    auto *range = new (std::nothrow) TextRange(this);
    if (!range) return E_OUTOFMEMORY;
    const HRESULT hr = ghostty_accessibility_range_from_point(state, &range->position, point.x, point.y);
    if (SUCCEEDED(hr)) *result = range;
    else range->Release();
    return hr;
}

} // namespace

// On failure the caller keeps `state`; otherwise the last reference to the
// provider destroys it.
extern "C" Provider *ghostty_accessibility_provider_create(void *state, HWND hwnd) {
    if (!load_api()) return nullptr;
    auto *provider = new (std::nothrow) Provider(state, hwnd);
    if (provider && !provider->init()) {
        operator delete(provider);
        return nullptr;
    }
    return provider;
}

extern "C" void ghostty_accessibility_provider_release(Provider *provider) { provider->Release(); }

extern "C" LRESULT ghostty_accessibility_provider_return(Provider *provider, HWND hwnd, WPARAM wparam, LPARAM lparam) {
    return api.return_provider(hwnd, wparam, lparam, provider);
}

// A window that returned a provider is being destroyed.
extern "C" void ghostty_accessibility_window_destroyed(HWND hwnd) {
    if (api.return_provider) api.return_provider(hwnd, 0, 0, nullptr);
}

extern "C" void ghostty_accessibility_provider_schedule_check(Provider *provider, DWORD delay_ms) {
    provider->schedule_check(delay_ms);
}

extern "C" void ghostty_accessibility_provider_focus_changed(Provider *provider) {
    provider->submit(Provider::focus_changed);
}

extern "C" void ghostty_accessibility_provider_disconnect(Provider *provider) {
    provider->submit(Provider::disconnect);
}

extern "C" BOOL ghostty_accessibility_clients_listening() {
    return api.clients_listening && api.clients_listening();
}

// Called from ghostty_accessibility_check, with no lock held: a client that
// handles an event can call the provider before the call returns.
extern "C" void ghostty_accessibility_provider_raise(Provider *provider, BOOL text, BOOL caret, BSTR output) {
    if (text) api.raise_event(provider, UIA_Text_TextChangedEventId);
    if (caret) api.raise_event(provider, UIA_Text_TextSelectionChangedEventId);
    if (!output || !api.raise_notification) return;
    // The kind, processing and activity ID that Windows Terminal uses, so
    // that screen reader settings for terminal output apply.
    BSTR activity = SysAllocString(L"TerminalTextOutput");
    if (activity) api.raise_notification(provider, NotificationKind_ActionCompleted,
                                         NotificationProcessing_All, output, activity);
    SysFreeString(activity);
}
