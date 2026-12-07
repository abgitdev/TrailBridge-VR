#include "runtime.hpp"
#include "frame_trace.hpp"

#include <windows.h>

#include <d3d11.h>
#include <d3dcompiler.h>
#include <dxgi.h>

#include <array>
#include <cstdint>
#include <memory>
#include <new>
#include <utility>

#include "control.hpp"

namespace {

constexpr uintptr_t kFirstSwapchainHandle = static_cast<uintptr_t>(0x30000);
constexpr uintptr_t kSwapchainHandleStride = static_cast<uintptr_t>(0x10);
constexpr uint32_t kSwapchainImageCount = 3;
constexpr uint32_t kMaxArraySize = 2;
constexpr size_t kMaxSwapchains = 4;

constexpr std::array<DXGI_FORMAT, 4> kSupportedFormats = {
    // Runtime order is preference order. Keep the CoreVideo-native BGRA
    // formats first; the compositor wraps RGBA IOSurfaces directly in Metal.
    DXGI_FORMAT_B8G8R8A8_UNORM,
    DXGI_FORMAT_B8G8R8A8_UNORM_SRGB,
    DXGI_FORMAT_R8G8B8A8_UNORM,
    DXGI_FORMAT_R8G8B8A8_UNORM_SRGB,
};

// OpenComposite copies an OpenVR overlay texture into a swapchain of the
// texture's own format, and a Unity game can hand it a BC1 (DXT1) texture:
// The Thrill of the Fight shows a 2048x2048 BC1_UNORM_SRGB overlay. BC1 is
// the only block-compressed format OpenComposite knows. Such an image can be
// neither a render target nor an IOSurface, so these swapchains are for
// sampling and copying only and may appear in quad layers alone.
constexpr std::array<DXGI_FORMAT, 2> kQuadOnlyFormats = {
    DXGI_FORMAT_BC1_UNORM,
    DXGI_FORMAT_BC1_UNORM_SRGB,
};

enum class ImageState {
    Available,
    Acquired,
    Waited,
};

struct BC1Export {
    ID3D11DeviceContext* context = nullptr;
    ID3D11VertexShader* vertex = nullptr;
    ID3D11PixelShader* pixel = nullptr;
    ~BC1Export();

    HRESULT initialize(ID3D11Device* device, bool isArray);
    bool copy(ID3D11DeviceContext* immediate, ID3D11Texture2D* source,
              UINT slice, ID3D11Texture2D* destination);
};

struct SwapchainRecord {
    XrSwapchain handle = XR_NULL_HANDLE;
    XrSession session = XR_NULL_HANDLE;
    std::array<ID3D11Texture2D*, kSwapchainImageCount> textures{};
    // Array and multi-level swapchains stay private to the game/DXMT device.
    // Level 0 of each array slice is copied into one simple IOSurface-backed
    // 2D texture before the frame fence is signalled so the native daemon can
    // map it zero-copy; an IOSurface holds one level only.
    std::array<
        std::array<ID3D11Texture2D*, kMaxArraySize>,
        kSwapchainImageCount>
        exportTextures{};
    std::array<ImageState, kSwapchainImageCount> imageStates{};
    // Wait and release apply to the oldest acquired image (OpenXR FIFO), so
    // each acquire is stamped with a monotonically increasing sequence.
    std::array<uint64_t, kSwapchainImageCount> acquireSequence{};
    uint64_t nextAcquireSequence = 1;
    uint32_t nextAcquireIndex = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t arraySize = 0;
    uint32_t mipCount = 1;
    std::unique_ptr<BC1Export> bc1Export;
    std::array<std::array<bool, kMaxArraySize>, kSwapchainImageCount> exported{};
    bool projectionFormat = true;
    bool registered = false;
    bool everReleased = false;
    uint32_t lastReleasedIndex = 0;
};

SRWLOCK gSwapchainLock = SRWLOCK_INIT;
uintptr_t gNextSwapchainHandle = kFirstSwapchainHandle;
std::array<SwapchainRecord, kMaxSwapchains> gSwapchains{};

template <typename Interface>
void release(Interface*& object) {
    if (object != nullptr) {
        object->Release();
        object = nullptr;
    }
}

BC1Export::~BC1Export() {
    release(context);
    release(vertex);
    release(pixel);
}

HRESULT BC1Export::initialize(ID3D11Device* device, bool isArray) {
    constexpr char shader[] = R"(
        float4 vertexMain(uint id : SV_VertexID) : SV_Position {
            return float4((id == 1) ? 3 : -1, (id == 2) ? -3 : 1, 0, 1);
        }
        #ifdef ARRAY_SOURCE
        Texture2DArray<float4> image : register(t0);
        float4 pixelMain(float4 pos : SV_Position) : SV_Target {
            return image.Load(int4(int2(pos.xy), 0, 0));
        }
        #else
        Texture2D<float4> image : register(t0);
        float4 pixelMain(float4 pos : SV_Position) : SV_Target {
            return image.Load(int3(int2(pos.xy), 0));
        }
        #endif
    )";
    HRESULT result = device->CreateDeferredContext(0, &context);
    ID3DBlob* code = nullptr;
    if (SUCCEEDED(result)) {
        result = D3DCompile(shader, sizeof(shader) - 1, nullptr, nullptr, nullptr,
                            "vertexMain", "vs_5_0", 0, 0, &code, nullptr);
    }
    if (SUCCEEDED(result)) {
        result = device->CreateVertexShader(code->GetBufferPointer(), code->GetBufferSize(),
                                            nullptr, &vertex);
    }
    release(code);
    const D3D_SHADER_MACRO defines[] = {{"ARRAY_SOURCE", "1"}, {nullptr, nullptr}};
    if (SUCCEEDED(result)) {
        result = D3DCompile(shader, sizeof(shader) - 1, nullptr, isArray ? defines : nullptr,
                            nullptr, "pixelMain", "ps_5_0", 0, 0, &code, nullptr);
    }
    if (SUCCEEDED(result)) {
        result = device->CreatePixelShader(code->GetBufferPointer(), code->GetBufferSize(),
                                           nullptr, &pixel);
    }
    release(code);
    return result;
}

bool BC1Export::copy(
    ID3D11DeviceContext* immediate, ID3D11Texture2D* source, UINT slice,
    ID3D11Texture2D* destination) {
    D3D11_TEXTURE2D_DESC desc{};
    source->GetDesc(&desc);
    D3D11_SHADER_RESOURCE_VIEW_DESC view{};
    view.Format = desc.Format;
    if (desc.ArraySize > 1) {
        view.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2DARRAY;
        view.Texture2DArray.MipLevels = 1;
        view.Texture2DArray.FirstArraySlice = slice;
        view.Texture2DArray.ArraySize = 1;
    } else {
        view.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
        view.Texture2D.MipLevels = 1;
    }
    ID3D11Device* device = nullptr;
    context->GetDevice(&device);
    ID3D11ShaderResourceView* input = nullptr;
    ID3D11RenderTargetView* output = nullptr;
    HRESULT result = device->CreateShaderResourceView(source, &view, &input);
    if (SUCCEEDED(result)) {
        result = device->CreateRenderTargetView(destination, nullptr, &output);
    }
    release(device);
    ID3D11CommandList* commands = nullptr;
    if (SUCCEEDED(result)) {
        const D3D11_VIEWPORT viewport{
            0, 0, static_cast<float>(desc.Width), static_cast<float>(desc.Height), 0, 1};
        context->RSSetViewports(1, &viewport);
        context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        context->VSSetShader(vertex, nullptr, 0);
        context->PSSetShader(pixel, nullptr, 0);
        context->PSSetShaderResources(0, 1, &input);
        context->OMSetRenderTargets(1, &output, nullptr);
        context->Draw(3, 0);
        result = context->FinishCommandList(FALSE, &commands);
        if (SUCCEEDED(result)) {
            immediate->ExecuteCommandList(commands, TRUE);
        }
    }
    release(commands);
    release(output);
    release(input);
    return SUCCEEDED(result);
}

// UE4 titles use B8G8R8A8_TYPELESS; OpenComposite also hands over
// R8G8B8A8_TYPELESS. They rely on their own resource views for the sRGB/linear
// interpretation. Back each request with the corresponding typed UNORM
// format the compositor can export instead of rejecting the swapchain.
DXGI_FORMAT normalizeFormat(int64_t format) {
    if (format == static_cast<int64_t>(DXGI_FORMAT_B8G8R8A8_TYPELESS)) {
        return DXGI_FORMAT_B8G8R8A8_UNORM;
    }
    if (format == static_cast<int64_t>(DXGI_FORMAT_R8G8B8A8_TYPELESS)) {
        return DXGI_FORMAT_R8G8B8A8_UNORM;
    }
    return static_cast<DXGI_FORMAT>(format);
}

bool isSupportedFormat(int64_t format) {
    const DXGI_FORMAT normalized = normalizeFormat(format);
    for (DXGI_FORMAT supported : kSupportedFormats) {
        if (normalized == supported) {
            return true;
        }
    }
    return false;
}

bool isQuadOnlyFormat(int64_t format) {
    for (DXGI_FORMAT quadOnly : kQuadOnlyFormats) {
        if (format == static_cast<int64_t>(quadOnly)) {
            return true;
        }
    }
    return false;
}

UINT bindFlagsForUsage(XrSwapchainUsageFlags usageFlags) {
    UINT bindFlags = 0;
    if ((usageFlags & XR_SWAPCHAIN_USAGE_SAMPLED_BIT) != 0) {
        bindFlags |= D3D11_BIND_SHADER_RESOURCE;
    }
    if ((usageFlags & XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT) != 0) {
        bindFlags |= D3D11_BIND_RENDER_TARGET;
    }
    if ((usageFlags & XR_SWAPCHAIN_USAGE_UNORDERED_ACCESS_BIT) != 0) {
        bindFlags |= D3D11_BIND_UNORDERED_ACCESS;
    }
    return bindFlags;
}

void releaseTextures(std::array<ID3D11Texture2D*, kSwapchainImageCount>& textures) {
    for (ID3D11Texture2D*& texture : textures) {
        release(texture);
    }
}

void releaseExportTextures(
    std::array<
        std::array<ID3D11Texture2D*, kMaxArraySize>,
        kSwapchainImageCount>& textures) {
    for (auto& image : textures) {
        for (ID3D11Texture2D*& texture : image) {
            release(texture);
        }
    }
}

SwapchainRecord* findSwapchainLocked(XrSwapchain swapchain) {
    for (SwapchainRecord& record : gSwapchains) {
        if (record.handle == swapchain) {
            return &record;
        }
    }
    return nullptr;
}

// Returns kSwapchainImageCount when no image is in the requested state.
uint32_t oldestImageInStateLocked(const SwapchainRecord& record, ImageState state) {
    uint32_t oldest = kSwapchainImageCount;
    for (uint32_t index = 0; index < kSwapchainImageCount; ++index) {
        if (record.imageStates[index] == state &&
            (oldest == kSwapchainImageCount ||
             record.acquireSequence[index] < record.acquireSequence[oldest])) {
            oldest = index;
        }
    }
    return oldest;
}

// The longest mip chain a width x height image has, within Direct3D 11's limit.
uint32_t maxMipCount(uint32_t width, uint32_t height) {
    uint32_t levels = 1;
    for (uint32_t size = width > height ? width : height; size > 1; size >>= 1) {
        ++levels;
    }
    return levels < D3D11_REQ_MIP_LEVELS ? levels : D3D11_REQ_MIP_LEVELS;
}

}  // namespace

namespace basalt {

XrResult XRAPI_CALL enumerateSwapchainFormats(
    XrSession session,
    uint32_t formatCapacityInput,
    uint32_t* formatCountOutput,
    int64_t* formats) {
    if (!isValidSession(session)) {
        return XR_ERROR_HANDLE_INVALID;
    }
    if (formatCountOutput == nullptr) {
        return XR_ERROR_VALIDATION_FAILURE;
    }

    // Quad-only formats come last, after every format a game can render into.
    constexpr size_t kFormatCount = kSupportedFormats.size() + kQuadOnlyFormats.size();
    *formatCountOutput = static_cast<uint32_t>(kFormatCount);
    if (formatCapacityInput == 0) {
        return XR_SUCCESS;
    }
    if (formats == nullptr) {
        return XR_ERROR_VALIDATION_FAILURE;
    }
    if (formatCapacityInput < kFormatCount) {
        return XR_ERROR_SIZE_INSUFFICIENT;
    }
    size_t index = 0;
    for (DXGI_FORMAT format : kSupportedFormats) {
        formats[index++] = static_cast<int64_t>(format);
    }
    for (DXGI_FORMAT format : kQuadOnlyFormats) {
        formats[index++] = static_cast<int64_t>(format);
    }
    return XR_SUCCESS;
}

XrResult XRAPI_CALL createSwapchain(
    XrSession session,
    const XrSwapchainCreateInfo* createInfo,
    XrSwapchain* swapchain) {
    if (!isValidSession(session)) {
        return XR_ERROR_HANDLE_INVALID;
    }
    if (swapchain == nullptr) {
        return XR_ERROR_VALIDATION_FAILURE;
    }
    *swapchain = XR_NULL_HANDLE;
    if (createInfo == nullptr || createInfo->type != XR_TYPE_SWAPCHAIN_CREATE_INFO ||
        createInfo->createFlags != 0 || createInfo->usageFlags == 0 ||
        createInfo->width == 0 || createInfo->height == 0 ||
        createInfo->width > basalt::kMaxSwapchainWidth ||
        createInfo->height > basalt::kMaxSwapchainHeight ||
        createInfo->arraySize == 0 || createInfo->arraySize > kMaxArraySize ||
        createInfo->faceCount != 1 || createInfo->mipCount == 0 ||
        createInfo->mipCount > maxMipCount(createInfo->width, createInfo->height) ||
        createInfo->sampleCount != 1) {
        return XR_ERROR_VALIDATION_FAILURE;
    }
    const bool quadOnly = isQuadOnlyFormat(createInfo->format);
    if (!quadOnly && !isSupportedFormat(createInfo->format)) {
        return XR_ERROR_SWAPCHAIN_FORMAT_UNSUPPORTED;
    }
    if ((createInfo->usageFlags & XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) != 0) {
        return XR_ERROR_SWAPCHAIN_FORMAT_UNSUPPORTED;
    }
    if (quadOnly &&
        (createInfo->usageFlags & XR_SWAPCHAIN_USAGE_UNORDERED_ACCESS_BIT) != 0) {
        return XR_ERROR_FEATURE_UNSUPPORTED;
    }

    ID3D11Device* device = retainSessionDevice(session);
    if (device == nullptr) {
        return XR_ERROR_HANDLE_INVALID;
    }

    D3D11_TEXTURE2D_DESC description{};
    description.Width = createInfo->width;
    description.Height = createInfo->height;
    // The images have the levels the application asked for. OpenComposite
    // asks for the mip count of the game's own texture (a full chain for an
    // overlay in The Thrill of the Fight) and copies into level 0.
    description.MipLevels = createInfo->mipCount;
    description.ArraySize = createInfo->arraySize;
    description.Format = normalizeFormat(createInfo->format);
    description.SampleDesc.Count = createInfo->sampleCount;
    description.Usage = D3D11_USAGE_DEFAULT;
    // OpenComposite asks for colour-attachment use on every overlay swapchain
    // and makes a render-target view it draws into only for flipped overlays
    // with invertUsingShaders, which TrailBridge's opencomposite.ini leaves
    // off. Refusing the flag (XR_ERROR_FEATURE_UNSUPPORTED) would stop the
    // game, and DXMT creates that view on a sampled-only texture, so a
    // quad-only image is deliberately bound for sampling alone.
    description.BindFlags = quadOnly
        ? D3D11_BIND_SHADER_RESOURCE : bindFlagsForUsage(createInfo->usageFlags);
    // A simple swapchain image is exported directly. A texture array cannot
    // be IOSurface-backed, so it remains private and receives per-slice
    // export textures below.
    const bool connected = controlActive(session);
    const bool exportsCopies = quadOnly ? connected
        : createInfo->arraySize > 1 || createInfo->mipCount > 1;
    const DXGI_FORMAT exportFormat = !quadOnly ? description.Format
        : description.Format == DXGI_FORMAT_BC1_UNORM_SRGB
            ? DXGI_FORMAT_R8G8B8A8_UNORM_SRGB : DXGI_FORMAT_R8G8B8A8_UNORM;
    description.MiscFlags = quadOnly || exportsCopies
        ? 0 : D3D11_RESOURCE_MISC_SHARED_NTHANDLE;

    std::array<ID3D11Texture2D*, kSwapchainImageCount> textures{};
    std::array<
        std::array<ID3D11Texture2D*, kMaxArraySize>,
        kSwapchainImageCount>
        exportTextures{};
    HRESULT result = S_OK;
    for (ID3D11Texture2D*& texture : textures) {
        result = device->CreateTexture2D(&description, nullptr, &texture);
        if (FAILED(result)) {
            break;
        }
    }
    if (SUCCEEDED(result) && exportsCopies) {
        D3D11_TEXTURE2D_DESC exportDescription = description;
        exportDescription.ArraySize = 1;
        exportDescription.MipLevels = 1;
        exportDescription.Format = exportFormat;
        exportDescription.BindFlags = quadOnly
            ? D3D11_BIND_RENDER_TARGET : D3D11_BIND_SHADER_RESOURCE;
        exportDescription.MiscFlags = D3D11_RESOURCE_MISC_SHARED_NTHANDLE;
        for (uint32_t image = 0;
             image < kSwapchainImageCount && SUCCEEDED(result); ++image) {
            for (uint32_t slice = 0; slice < createInfo->arraySize; ++slice) {
                result = device->CreateTexture2D(
                    &exportDescription, nullptr,
                    &exportTextures[image][slice]);
                if (FAILED(result)) {
                    break;
                }
            }
        }
    }
    std::unique_ptr<BC1Export> bc1Export;
    if (SUCCEEDED(result) && quadOnly && connected) {
        bc1Export.reset(new (std::nothrow) BC1Export);
        result = bc1Export ? bc1Export->initialize(device, createInfo->arraySize > 1)
                           : E_OUTOFMEMORY;
    }
    std::array<uint32_t, kSwapchainImageCount * kMaxArraySize> iosurfaceIds{};
    bool allBacked = connected && SUCCEEDED(result);
    if (allBacked) {
        for (uint32_t image = 0; image < kSwapchainImageCount; ++image) {
            for (uint32_t slice = 0; slice < createInfo->arraySize; ++slice) {
                const uint32_t flatIndex = image * createInfo->arraySize + slice;
                iosurfaceIds[flatIndex] = queryTextureIOSurfaceId(
                    exportsCopies ? exportTextures[image][slice] : textures[image]);
                allBacked = allBacked && iosurfaceIds[flatIndex] != 0;
            }
        }
        if (quadOnly && !allBacked) {
            result = E_FAIL;
        }
    }
    release(device);
    if (FAILED(result)) {
        releaseTextures(textures);
        releaseExportTextures(exportTextures);
        return XR_ERROR_RUNTIME_FAILURE;
    }

    AcquireSRWLockExclusive(&gSwapchainLock);
    if (!isValidSession(session)) {
        ReleaseSRWLockExclusive(&gSwapchainLock);
        releaseTextures(textures);
        releaseExportTextures(exportTextures);
        return XR_ERROR_HANDLE_INVALID;
    }
    SwapchainRecord* available = nullptr;
    for (SwapchainRecord& record : gSwapchains) {
        if (record.handle == XR_NULL_HANDLE) {
            available = &record;
            break;
        }
    }
    if (available == nullptr ||
        gNextSwapchainHandle > UINTPTR_MAX - kSwapchainHandleStride) {
        ReleaseSRWLockExclusive(&gSwapchainLock);
        releaseTextures(textures);
        releaseExportTextures(exportTextures);
        return XR_ERROR_LIMIT_REACHED;
    }

    available->handle = reinterpret_cast<XrSwapchain>(gNextSwapchainHandle);
    gNextSwapchainHandle += kSwapchainHandleStride;
    available->session = session;
    available->textures = textures;
    available->exportTextures = exportTextures;
    available->imageStates.fill(ImageState::Available);
    available->nextAcquireIndex = 0;
    available->width = createInfo->width;
    available->height = createInfo->height;
    available->arraySize = createInfo->arraySize;
    available->mipCount = createInfo->mipCount;
    available->projectionFormat = !quadOnly;
    available->registered = allBacked;
    available->bc1Export = std::move(bc1Export);
    available->everReleased = false;
    available->lastReleasedIndex = 0;
    *swapchain = available->handle;
    ReleaseSRWLockExclusive(&gSwapchainLock);

    if (allBacked) {
        controlRegisterSwapchain(
            *swapchain, createInfo->width, createInfo->height, exportFormat,
            iosurfaceIds.data(), kSwapchainImageCount * createInfo->arraySize);
    }
    return XR_SUCCESS;
}

XrResult XRAPI_CALL destroySwapchain(XrSwapchain swapchain) {
    if (swapchain == XR_NULL_HANDLE) {
        return XR_ERROR_HANDLE_INVALID;
    }

    std::array<ID3D11Texture2D*, kSwapchainImageCount> textures{};
    std::array<
        std::array<ID3D11Texture2D*, kMaxArraySize>,
        kSwapchainImageCount>
        exportTextures{};
    AcquireSRWLockExclusive(&gSwapchainLock);
    SwapchainRecord* record = findSwapchainLocked(swapchain);
    if (record == nullptr) {
        ReleaseSRWLockExclusive(&gSwapchainLock);
        return XR_ERROR_HANDLE_INVALID;
    }
    textures = record->textures;
    exportTextures = record->exportTextures;
    const bool registered = record->registered;
    record->textures.fill(nullptr);
    for (auto& image : record->exportTextures) {
        image.fill(nullptr);
    }
    *record = {};
    ReleaseSRWLockExclusive(&gSwapchainLock);
    // The daemon holds IOSurface retains until this ack (or disconnect), so
    // the textures may only be released afterwards.
    if (registered) {
        controlUnregisterSwapchain(swapchain);
    }
    releaseTextures(textures);
    releaseExportTextures(exportTextures);
    return XR_SUCCESS;
}

XrResult XRAPI_CALL enumerateSwapchainImages(
    XrSwapchain swapchain,
    uint32_t imageCapacityInput,
    uint32_t* imageCountOutput,
    XrSwapchainImageBaseHeader* images) {
    if (imageCountOutput == nullptr) {
        return XR_ERROR_VALIDATION_FAILURE;
    }

    AcquireSRWLockShared(&gSwapchainLock);
    const SwapchainRecord* record = findSwapchainLocked(swapchain);
    if (swapchain == XR_NULL_HANDLE || record == nullptr) {
        ReleaseSRWLockShared(&gSwapchainLock);
        return XR_ERROR_HANDLE_INVALID;
    }
    *imageCountOutput = kSwapchainImageCount;
    if (imageCapacityInput == 0) {
        ReleaseSRWLockShared(&gSwapchainLock);
        return XR_SUCCESS;
    }
    if (images == nullptr) {
        ReleaseSRWLockShared(&gSwapchainLock);
        return XR_ERROR_VALIDATION_FAILURE;
    }
    if (imageCapacityInput < kSwapchainImageCount) {
        ReleaseSRWLockShared(&gSwapchainLock);
        return XR_ERROR_SIZE_INSUFFICIENT;
    }

    auto* d3dImages = reinterpret_cast<XrSwapchainImageD3D11KHR*>(images);
    for (uint32_t index = 0; index < kSwapchainImageCount; ++index) {
        if (d3dImages[index].type != XR_TYPE_SWAPCHAIN_IMAGE_D3D11_KHR) {
            ReleaseSRWLockShared(&gSwapchainLock);
            return XR_ERROR_VALIDATION_FAILURE;
        }
    }
    for (uint32_t index = 0; index < kSwapchainImageCount; ++index) {
        d3dImages[index].texture = record->textures[index];
    }
    ReleaseSRWLockShared(&gSwapchainLock);
    return XR_SUCCESS;
}

XrResult XRAPI_CALL acquireSwapchainImage(
    XrSwapchain swapchain,
    const XrSwapchainImageAcquireInfo* acquireInfo,
    uint32_t* index) {
    if (index == nullptr) {
        return XR_ERROR_VALIDATION_FAILURE;
    }
    *index = UINT32_MAX;
    if (acquireInfo == nullptr || acquireInfo->type != XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO) {
        return XR_ERROR_VALIDATION_FAILURE;
    }

    AcquireSRWLockExclusive(&gSwapchainLock);
    SwapchainRecord* record = findSwapchainLocked(swapchain);
    if (swapchain == XR_NULL_HANDLE || record == nullptr) {
        ReleaseSRWLockExclusive(&gSwapchainLock);
        return XR_ERROR_HANDLE_INVALID;
    }
    for (uint32_t offset = 0; offset < kSwapchainImageCount; ++offset) {
        const uint32_t candidate =
            (record->nextAcquireIndex + offset) % kSwapchainImageCount;
        if (record->imageStates[candidate] == ImageState::Available) {
            record->imageStates[candidate] = ImageState::Acquired;
            record->acquireSequence[candidate] = record->nextAcquireSequence++;
            record->nextAcquireIndex = (candidate + 1) % kSwapchainImageCount;
            *index = candidate;
            if (frameTraceEnabled()) {
                TraceRecord r; r.kind = TraceKind::Acquire; r.time = frameTraceNow();
                r.eyes[0].swapchain = reinterpret_cast<uintptr_t>(swapchain);
                r.eyes[0].image = candidate; frameTracePush(r);
            }
            ReleaseSRWLockExclusive(&gSwapchainLock);
            return XR_SUCCESS;
        }
    }
    ReleaseSRWLockExclusive(&gSwapchainLock);
    return XR_ERROR_CALL_ORDER_INVALID;
}

XrResult XRAPI_CALL waitSwapchainImage(
    XrSwapchain swapchain,
    const XrSwapchainImageWaitInfo* waitInfo) {
    if (waitInfo == nullptr || waitInfo->type != XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO) {
        return XR_ERROR_VALIDATION_FAILURE;
    }

    AcquireSRWLockExclusive(&gSwapchainLock);
    SwapchainRecord* record = findSwapchainLocked(swapchain);
    if (swapchain == XR_NULL_HANDLE || record == nullptr) {
        ReleaseSRWLockExclusive(&gSwapchainLock);
        return XR_ERROR_HANDLE_INVALID;
    }
    const uint32_t index = oldestImageInStateLocked(*record, ImageState::Acquired);
    if (index < kSwapchainImageCount) {
        record->imageStates[index] = ImageState::Waited;
        ReleaseSRWLockExclusive(&gSwapchainLock);
        return XR_SUCCESS;
    }
    ReleaseSRWLockExclusive(&gSwapchainLock);
    return XR_ERROR_CALL_ORDER_INVALID;
}

XrResult XRAPI_CALL releaseSwapchainImage(
    XrSwapchain swapchain,
    const XrSwapchainImageReleaseInfo* releaseInfo) {
    if (releaseInfo == nullptr || releaseInfo->type != XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO) {
        return XR_ERROR_VALIDATION_FAILURE;
    }

    AcquireSRWLockExclusive(&gSwapchainLock);
    SwapchainRecord* record = findSwapchainLocked(swapchain);
    if (swapchain == XR_NULL_HANDLE || record == nullptr) {
        ReleaseSRWLockExclusive(&gSwapchainLock);
        return XR_ERROR_HANDLE_INVALID;
    }
    const uint32_t index = oldestImageInStateLocked(*record, ImageState::Waited);
    if (index < kSwapchainImageCount) {
        record->imageStates[index] = ImageState::Available;
        record->everReleased = true;
        record->lastReleasedIndex = index;
        record->exported[index].fill(false);
        if (frameTraceEnabled()) {
            TraceRecord r; r.kind = TraceKind::Release; r.time = frameTraceNow();
            r.eyes[0].swapchain = reinterpret_cast<uintptr_t>(swapchain);
            r.eyes[0].image = index; frameTracePush(r);
        }
        ReleaseSRWLockExclusive(&gSwapchainLock);
        return XR_SUCCESS;
    }
    ReleaseSRWLockExclusive(&gSwapchainLock);
    return XR_ERROR_CALL_ORDER_INVALID;
}

bool getSwapchainSubmitState(
    XrSwapchain swapchain,
    XrSession* session,
    uint32_t* width,
    uint32_t* height,
    uint32_t* arraySize,
    bool* exportable,
    bool* hasReleasedImage,
    uint32_t* lastReleasedIndex) {
    if (swapchain == XR_NULL_HANDLE) {
        return false;
    }
    AcquireSRWLockShared(&gSwapchainLock);
    const SwapchainRecord* record = findSwapchainLocked(swapchain);
    if (record != nullptr) {
        if (session != nullptr) {
            *session = record->session;
        }
        if (width != nullptr) {
            *width = record->width;
        }
        if (height != nullptr) {
            *height = record->height;
        }
        if (arraySize != nullptr) {
            *arraySize = record->arraySize;
        }
        if (exportable != nullptr) {
            *exportable = record->projectionFormat;
        }
        if (hasReleasedImage != nullptr) {
            *hasReleasedImage = record->everReleased;
        }
        if (lastReleasedIndex != nullptr) {
            *lastReleasedIndex = record->lastReleasedIndex;
        }
    }
    ReleaseSRWLockShared(&gSwapchainLock);
    return record != nullptr;
}

bool prepareSwapchainViewForExport(
    ID3D11DeviceContext* context,
    ControlFrameView* view) {
    if (context == nullptr || view == nullptr ||
        view->imageIndex >= kSwapchainImageCount) {
        return false;
    }
    const XrSwapchain swapchain =
        reinterpret_cast<XrSwapchain>(static_cast<uintptr_t>(view->swapchainId));
    AcquireSRWLockExclusive(&gSwapchainLock);
    SwapchainRecord* record = findSwapchainLocked(swapchain);
    if (record == nullptr || !record->registered ||
        view->imageArrayIndex >= record->arraySize) {
        ReleaseSRWLockExclusive(&gSwapchainLock);
        return false;
    }
    const uint32_t sourceImage = view->imageIndex;
    const uint32_t sourceSlice = view->imageArrayIndex;
    if (!record->exported[sourceImage][sourceSlice] &&
        (record->bc1Export || record->arraySize > 1 || record->mipCount > 1)) {
        ID3D11Texture2D* destination =
            record->exportTextures[sourceImage][sourceSlice];
        ID3D11Texture2D* source = record->textures[sourceImage];
        if (destination == nullptr || source == nullptr) {
            ReleaseSRWLockExclusive(&gSwapchainLock);
            return false;
        }
        if (record->bc1Export) {
            if (!record->bc1Export->copy(context, source, sourceSlice, destination)) {
                ReleaseSRWLockExclusive(&gSwapchainLock);
                return false;
            }
        } else {
            context->CopySubresourceRegion(
                destination, 0, 0, 0, 0,
                source, D3D11CalcSubresource(0, sourceSlice, record->mipCount), nullptr);
        }
    }
    record->exported[sourceImage][sourceSlice] = true;
    view->imageIndex = sourceImage * record->arraySize + sourceSlice;
    ReleaseSRWLockExclusive(&gSwapchainLock);
    return true;
}

void invalidateSwapchainForSession(XrSession session) {
    std::array<
        std::array<ID3D11Texture2D*, kSwapchainImageCount>,
        kMaxSwapchains>
        textures{};
    std::array<
        std::array<
            std::array<ID3D11Texture2D*, kMaxArraySize>,
            kSwapchainImageCount>,
        kMaxSwapchains>
        exportTextures{};
    std::array<XrSwapchain, kMaxSwapchains> handles{};
    std::array<bool, kMaxSwapchains> registered{};
    size_t textureSetCount = 0;
    AcquireSRWLockExclusive(&gSwapchainLock);
    for (SwapchainRecord& record : gSwapchains) {
        if (record.session == session) {
            textures[textureSetCount] = record.textures;
            exportTextures[textureSetCount] = record.exportTextures;
            handles[textureSetCount] = record.handle;
            registered[textureSetCount] = record.registered;
            ++textureSetCount;
            record.textures.fill(nullptr);
            for (auto& image : record.exportTextures) {
                image.fill(nullptr);
            }
            record = {};
        }
    }
    ReleaseSRWLockExclusive(&gSwapchainLock);
    for (size_t index = 0; index < textureSetCount; ++index) {
        // Session teardown has already closed the control connection, making
        // this a no-op there; it matters on other invalidation orderings.
        if (registered[index]) {
            controlUnregisterSwapchain(handles[index]);
        }
        releaseTextures(textures[index]);
        releaseExportTextures(exportTextures[index]);
    }
}

}  // namespace basalt
