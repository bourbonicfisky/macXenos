/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2020 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/xam/content_manager.h"

#include <algorithm>

#include "third_party/fmt/include/fmt/format.h"
#include "xenia/base/clock.h"
#include "xenia/base/filesystem.h"
#include "xenia/base/logging.h"
#include "xenia/base/string.h"
#include "xenia/emulator.h"
#include "xenia/kernel/kernel_state.h"
#include "xenia/kernel/xam/user_profile.h"
#include "xenia/kernel/xfile.h"
#include "xenia/kernel/xobject.h"
#include "xenia/vfs/devices/host_path_device.h"
#include "xenia/vfs/devices/host_path_entry.h"
#include "xenia/vfs/devices/xcontent_container_device.h"

DECLARE_int32(license_mask);

DEFINE_bool(serve_disc_content, true,
            "Serve the content packages a multi-disc title installs from one "
            "of its discs (the launched image or a \"(Disc N)\" image beside "
            "it) when the content root has no copy.",
            "Content");

DEFINE_bool(content_thumbnail_beside_header, true,
            "Keep a content package's thumbnail beside its header "
            "(Headers/<type>/<name>.thumbnail.png), not as __thumbnail.png "
            "inside the package, and hide a __thumbnail.png that earlier "
            "builds left in a package from the title. Titles that list their "
            "save folder took that file for their save (Ridge Racer 6: "
            "\"Game Data is corrupted\"). Off restores the old layout.",
            "Content");

namespace xe {
namespace kernel {
namespace xam {

static const char* kThumbnailFileName = "__thumbnail.png";
static const char* kGameContentHeaderDirName = "Headers";
static const char* kSpaFilename = "spa.bin";

static int content_device_id_ = 0;

// An STFS package stored as one file (CON, LIVE or PIRS magic).
static bool IsPackageFile(const std::filesystem::path& path) {
  std::error_code ec;
  if (!std::filesystem::is_regular_file(path, ec)) {
    return false;
  }
  FILE* file = xe::filesystem::OpenFile(path, "rb");
  if (!file) {
    return false;
  }
  char magic[4] = {};
  const bool read = fread(magic, 1, sizeof(magic), file) == sizeof(magic);
  fclose(file);
  return read && (std::memcmp(magic, "CON ", 4) == 0 ||
                  std::memcmp(magic, "LIVE", 4) == 0 ||
                  std::memcmp(magic, "PIRS", 4) == 0);
}

ContentPackage::ContentPackage(KernelState* kernel_state,
                               const std::string_view root_name,
                               const XCONTENT_AGGREGATE_DATA& data,
                               const std::filesystem::path& package_path)
    : kernel_state_(kernel_state),
      root_name_(root_name),
      license_(cvars::license_mask) {
  device_path_ = fmt::format("\\Device\\Content\\{0}\\", ++content_device_id_);
  content_data_ = data;

  auto fs = kernel_state_->file_system();
  if (std::filesystem::is_regular_file(package_path)) {
    // A package a title copied onto the hard drive as one STFS file (Forza
    // Motorsport 4's Disc 2 install writes its four packages to
    // Partition1\Content raw), not a folder: mount it as the console would.
    auto container =
        vfs::XContentContainerDevice::CreateContentDevice(device_path_,
                                                          package_path);
    if (!container || !container->Initialize()) {
      XELOGE("Cannot mount content package {}", package_path);
      return;
    }
    license_ = container->license_mask();
    fs->RegisterDevice(std::move(container));
    fs->RegisterSymbolicLink(root_name_ + ":", device_path_);
    mounted_ = true;
    return;
  }
  auto device =
      std::make_unique<vfs::HostPathDevice>(device_path_, package_path, false);
  if (cvars::content_thumbnail_beside_header) {
    device->HideRootName(kThumbnailFileName);
  }
  device->Initialize();
  fs->RegisterDevice(std::move(device));
  fs->RegisterSymbolicLink(root_name_ + ":", device_path_);
  mounted_ = true;
}

ContentPackage::ContentPackage(KernelState* kernel_state,
                               const std::string_view root_name,
                               const XCONTENT_AGGREGATE_DATA& data,
                               vfs::Entry* package_entry)
    : kernel_state_(kernel_state),
      root_name_(root_name),
      license_(cvars::license_mask) {
  device_path_ = fmt::format("\\Device\\Content\\{0}\\", ++content_device_id_);
  content_data_ = data;

  auto device = vfs::XContentContainerDevice::CreateContentDevice(
      device_path_, package_entry);
  if (!device || !device->Initialize()) {
    XELOGE("Cannot mount content package {}", package_entry->absolute_path());
    return;
  }
  license_ = device->license_mask();

  auto fs = kernel_state_->file_system();
  fs->RegisterDevice(std::move(device));
  fs->RegisterSymbolicLink(root_name_ + ":", device_path_);
  mounted_ = true;
}

ContentPackage::~ContentPackage() {
  if (!mounted_) {
    return;
  }
  auto fs = kernel_state_->file_system();
  fs->UnregisterSymbolicLink(root_name_ + ":");
  fs->UnregisterDevice(device_path_);
}

void ContentPackage::LoadPackageLicenseMask(
    const std::filesystem::path header_path) {
  std::error_code ec;
  if (!std::filesystem::exists(header_path, ec)) {
    return;
  }

  auto file = xe::filesystem::OpenFile(header_path, "rb");
  if (!file) {
    return;
  }
  auto file_size = std::filesystem::file_size(header_path, ec);
  if (ec || file_size < sizeof(XCONTENT_AGGREGATE_DATA) + sizeof(license_)) {
    fclose(file);
    return;
  }

  fseek(file, sizeof(XCONTENT_AGGREGATE_DATA), SEEK_SET);
  size_t result = fread(&license_, 1, sizeof(license_), file);
  fclose(file);
}

ContentManager::ContentManager(KernelState* kernel_state,
                               const std::filesystem::path& root_path,
                               const std::filesystem::path& save_root_path)
    : kernel_state_(kernel_state),
      root_path_(root_path),
      save_root_path_(save_root_path) {}

ContentManager::~ContentManager() = default;

std::filesystem::path ContentManager::ResolvePackageRoot(
    uint64_t xuid, uint32_t title_id, XContentType content_type) const {
  if (title_id == kCurrentlyRunningTitleId) {
    title_id = kernel_state_->title_id();
  }

  auto xuid_str = fmt::format("{:016X}", xuid);
  auto title_id_str = fmt::format("{:08X}", title_id);
  auto content_type_str =
      fmt::format("{:08X}", static_cast<uint32_t>(content_type));

  // Package root path:
  // content_root/title_id/content_type/
  return RootPathFor(content_type) / xuid_str / title_id_str /
         content_type_str;
}

std::filesystem::path ContentManager::ResolvePackagePath(
    const uint64_t xuid, const XCONTENT_AGGREGATE_DATA& data,
    const uint32_t disc_number) {
  // Content path:
  // content_root/title_id/content_type/data_file_name/
  auto get_package_path = [&, data, disc_number](const uint32_t title_id) {
    uint64_t used_xuid =
        (data.xuid != -1 && data.xuid != 0) ? data.xuid.get() : xuid;

    // All DLCs are stored in common directory, so we need to override xuid for
    // them and probably some other types.
    if (data.content_type == XContentType::kMarketplaceContent) {
      used_xuid = 0;
    }

    auto package_root =
        ResolvePackageRoot(used_xuid, title_id, data.content_type);
    std::string final_name = xe::string_util::trim(data.file_name());
    std::filesystem::path package_path = package_root / xe::to_path(final_name);

    if (disc_number != -1) {
      package_path /= fmt::format("disc{:03}", disc_number);
    }
    return package_path;
  };

  if (data.content_type == XContentType::kPublisher) {
    const std::unordered_set<uint32_t> title_ids =
        FindPublisherTitleIds(xuid, data.title_id);

    for (const auto& title_id : title_ids) {
      auto package_path = get_package_path(title_id);

      std::error_code ec;
      if (!std::filesystem::exists(package_path, ec)) {
        continue;
      }
      return package_path;
    }
  }

  // Default handling for current title
  return get_package_path(data.title_id);
}

std::filesystem::path ContentManager::ResolvePackageHeaderPath(
    const std::string_view file_name, uint64_t xuid, uint32_t title_id,
    const XContentType content_type) const {
  if (title_id == kCurrentlyRunningTitleId) {
    title_id = kernel_state_->title_id();
  }

  if (content_type == XContentType::kMarketplaceContent) {
    xuid = 0;
  }

  auto xuid_str = fmt::format("{:016X}", xuid);
  auto title_id_str = fmt::format("{:08X}", title_id);
  auto content_type_str = fmt::format("{:08X}", uint32_t(content_type));
  std::string final_name =
      xe::string_util::trim(std::string(file_name)) + ".header";

  // Header root path:
  // content_root/xuid/title_id/Headers/content_type/
  return RootPathFor(content_type) / xuid_str / title_id_str /
         kGameContentHeaderDirName / content_type_str / final_name;
}

std::filesystem::path ContentManager::ResolvePackageThumbnailPath(
    const uint64_t xuid, const XCONTENT_AGGREGATE_DATA& data) const {
  // Same owner and title as WriteContentHeaderFile.
  const uint64_t used_xuid =
      (data.xuid != -1 && data.xuid != 0) ? data.xuid.get() : xuid;
  auto path = ResolvePackageHeaderPath(data.file_name(), used_xuid,
                                       data.title_id, data.content_type);
  path.replace_extension(".thumbnail.png");
  return path;
}

std::unordered_set<uint32_t> ContentManager::FindPublisherTitleIds(
    const uint64_t xuid, uint32_t base_title_id) const {
  if (base_title_id == kCurrentlyRunningTitleId) {
    base_title_id = kernel_state_->title_id();
  }
  std::unordered_set<uint32_t> title_ids = {};

  std::string publisher_id_regex =
      fmt::format("^{:04X}.*", static_cast<uint16_t>(base_title_id >> 16));
  // Get all publisher entries
  auto publisher_entries = xe::filesystem::FilterByName(
      xe::filesystem::ListDirectories(root_path_ /
                                      fmt::format("{:016X}", xuid)),
      std::regex(publisher_id_regex));

  for (const auto& entry : publisher_entries) {
    std::filesystem::path path_to_publisher_dir =
        entry.path / entry.name /
        fmt::format("{:08X}", static_cast<uint32_t>(XContentType::kPublisher));

    std::error_code ec;
    if (!std::filesystem::exists(path_to_publisher_dir, ec)) {
      continue;
    }

    title_ids.insert(xe::string_util::from_string<uint32_t>(
        xe::path_to_utf8(entry.name), true));
  }

  // Always remove current title. It will be handled differently
  if (title_ids.count(base_title_id)) {
    title_ids.erase(base_title_id);
  }
  return title_ids;
}

std::vector<XCONTENT_AGGREGATE_DATA> ContentManager::ListContent(
    const uint32_t device_id, const uint64_t xuid, const uint32_t title_id,
    const XContentType content_type) const {
  std::vector<XCONTENT_AGGREGATE_DATA> result;

  const uint32_t resolved_title_id =
      title_id == kCurrentlyRunningTitleId ? kernel_state_->title_id()
                                           : title_id;
  std::unordered_set<uint32_t> title_ids = {resolved_title_id};

  if (content_type == XContentType::kPublisher) {
    // FindPublisherTitleIds excludes the current title (ResolvePackagePath
    // falls through to it separately), so merge rather than replace; otherwise
    // a title cannot enumerate its own kPublisher packages (e.g. Mass Effect 1
    // New Game Plus career exports).
    auto publisher_title_ids = FindPublisherTitleIds(xuid, resolved_title_id);
    title_ids.insert(publisher_title_ids.begin(), publisher_title_ids.end());
  }

  for (const uint32_t& title_id : title_ids) {
    // Search path:
    // content_root/xuid/title_id/type_name/*
    auto package_root = ResolvePackageRoot(xuid, title_id, content_type);
    auto file_infos = xe::filesystem::ListFiles(package_root);

    for (const auto& file_info : file_infos) {
      if (file_info.type != xe::filesystem::FileInfo::Type::kDirectory &&
          !IsPackageFile(package_root / file_info.name)) {
        // Package folders, and packages a title copied in as one STFS file.
        continue;
      }

      XCONTENT_AGGREGATE_DATA content_data;
      if (XSUCCEEDED(ReadContentHeaderFile(xe::path_to_utf8(file_info.name),
                                           xuid, title_id, content_type,
                                           content_data))) {
        result.emplace_back(std::move(content_data));
      } else {
        content_data.device_id = device_id;
        content_data.content_type = content_type;
        content_data.set_display_name(xe::path_to_utf16(file_info.name));
        content_data.set_file_name(xe::path_to_utf8(file_info.name));
        content_data.title_id = title_id;
        content_data.xuid = xuid;
        result.emplace_back(std::move(content_data));
      }
    }

    if (xuid) {
      // A disc holds no user's content, only XUID 0's.
      continue;
    }
    for (vfs::Entry* package : ListDiscPackages(title_id, content_type)) {
      const std::string name = package->name();
      if (std::any_of(result.cbegin(), result.cend(),
                      [&](const XCONTENT_AGGREGATE_DATA& listed) {
                        return listed.file_name() == name;
                      })) {
        continue;
      }
      XCONTENT_AGGREGATE_DATA content_data;
      content_data.device_id = device_id;
      content_data.content_type = content_type;
      content_data.set_display_name(xe::to_utf16(name));
      content_data.set_file_name(name);
      content_data.title_id = title_id;
      content_data.xuid = xuid;
      result.emplace_back(std::move(content_data));
    }
  }
  return result;
}

const std::vector<std::unique_ptr<vfs::Device>>& ContentManager::ContentDiscs()
    const {
  std::lock_guard<std::mutex> lock(content_discs_mutex_);
  auto emulator = kernel_state_->emulator();
  if (!cvars::serve_disc_content || emulator->launch_path().empty() ||
      emulator->launch_path() == content_discs_launch_path_) {
    return content_discs_;
  }
  content_discs_launch_path_ = emulator->launch_path();
  // A package opened from the last title's discs may still be mounted.
  for (auto& disc : content_discs_) {
    retired_content_discs_.push_back(std::move(disc));
  }
  content_discs_.clear();

  const uint64_t scan_start_ms = Clock::QueryHostUptimeMillis();
  const auto paths = emulator->DiscSetPaths();
  // The launched disc is mounted a second time only when it has content.
  const bool launched_has_content =
      kernel_state_->file_system()->ResolvePath(
          std::string(kDefaultGameSymbolicLink) + "\\content") != nullptr;
  for (size_t i = 0; i < paths.size(); ++i) {
    if (!i && !launched_has_content) {
      continue;
    }
    auto device = emulator->CreateVfsDevice(
        paths[i], fmt::format("\\Device\\ContentDisc{}", i));
    if (!device || !device->is_gdfx() || !device->Initialize() ||
        !device->ResolvePath("content")) {
      continue;
    }
    XELOGI("Content: packages on {} are served from the disc",
           xe::path_to_utf8(paths[i].filename()));
    content_discs_.push_back(std::move(device));
  }
  if (paths.size() > 1) {
    XELOGI("Content: checked {} other disc images in {} ms", paths.size() - 1,
           Clock::QueryHostUptimeMillis() - scan_start_ms);
  }
  return content_discs_;
}

static std::string DiscPackageRoot(uint32_t title_id,
                                   const XContentType content_type) {
  return fmt::format("content\\{:016X}\\{:08X}\\{:08X}", uint64_t(0), title_id,
                     static_cast<uint32_t>(content_type));
}

std::vector<vfs::Entry*> ContentManager::ListDiscPackages(
    uint32_t title_id, const XContentType content_type) const {
  std::vector<vfs::Entry*> packages;
  if (content_type == XContentType::kSavedGame) {
    return packages;
  }
  if (title_id == kCurrentlyRunningTitleId) {
    title_id = kernel_state_->title_id();
  }
  const std::string root = DiscPackageRoot(title_id, content_type);
  for (const auto& disc : ContentDiscs()) {
    vfs::Entry* entry = disc->ResolvePath(root);
    if (!entry) {
      continue;
    }
    for (const auto& child : entry->children()) {
      if (!(child->attributes() & vfs::kFileAttributeDirectory)) {
        packages.push_back(child.get());
      }
    }
  }
  return packages;
}

vfs::Entry* ContentManager::ResolveDiscPackage(
    const XCONTENT_AGGREGATE_DATA& data) const {
  const std::string name = xe::string_util::trim(data.file_name());
  for (vfs::Entry* package :
       ListDiscPackages(data.title_id, data.content_type)) {
    if (xe::utf8::equal_case(package->name(), name)) {
      return package;
    }
  }
  return nullptr;
}

std::vector<XCONTENT_AGGREGATE_DATA> ContentManager::ListContentODD(
    const uint32_t device_id, const uint64_t xuid, const uint32_t title_id,
    const XContentType content_type) const {
  std::vector<XCONTENT_AGGREGATE_DATA> result;

  auto xuid_str = fmt::format("{:016X}", xuid);
  auto title_id_str = fmt::format("{:08X}", title_id);
  auto content_type_str =
      fmt::format("{:08X}", static_cast<uint32_t>(content_type));

  const std::filesystem::path game_content_path =
      std::filesystem::path(kDefaultGameSymbolicLink) / "content" / xuid_str /
      title_id_str / content_type_str;

  auto entry = kernel_state_->file_system()->ResolvePath(
      xe::path_to_utf8(game_content_path));

  if (!entry) {
    return {};
  }

  for (const auto& child : entry->children()) {
    XCONTENT_AGGREGATE_DATA content_data;

    content_data.device_id = device_id;
    content_data.content_type = content_type;
    content_data.set_display_name(xe::path_to_utf16(child->name()));
    content_data.set_file_name(xe::path_to_utf8(child->name()));
    content_data.title_id = title_id;
    content_data.xuid = xuid;
    result.emplace_back(std::move(content_data));
  }

  return result;
}

std::unique_ptr<ContentPackage> ContentManager::ResolvePackage(
    const std::string_view root_name, const uint64_t xuid,
    const XCONTENT_AGGREGATE_DATA& data, const uint32_t disc_number) {
  auto package_path = ResolvePackagePath(xuid, data, disc_number);
  std::error_code ec;
  if (!std::filesystem::exists(package_path, ec)) {
    vfs::Entry* disc_package =
        disc_number == -1 ? ResolveDiscPackage(data) : nullptr;
    if (!disc_package) {
      return nullptr;
    }
    auto global_lock = global_critical_region_.Acquire();
    auto package = std::make_unique<ContentPackage>(kernel_state_, root_name,
                                                    data, disc_package);
    if (!package->is_mounted()) {
      return nullptr;
    }
    XELOGI("Content: {} is served from {}", root_name,
           disc_package->absolute_path());
    return package;
  }

  auto global_lock = global_critical_region_.Acquire();

  auto package = std::make_unique<ContentPackage>(kernel_state_, root_name,
                                                  data, package_path);
  if (!package->is_mounted()) {
    return nullptr;
  }
  return package;
}

bool ContentManager::ContentExists(const uint64_t xuid,
                                   const XCONTENT_AGGREGATE_DATA& data) {
  auto path = ResolvePackagePath(xuid, data);
  std::error_code ec;
  return std::filesystem::exists(path, ec) || ResolveDiscPackage(data);
}

X_RESULT ContentManager::WriteContentHeaderFile(const uint64_t xuid,
                                                XCONTENT_AGGREGATE_DATA data) {
  if (data.title_id == -1) {
    data.title_id = kernel_state_->title_id();
  }
  if (data.xuid == -1) {
    data.xuid = xuid;
  }
  uint64_t used_xuid =
      (data.xuid != -1 && data.xuid != 0) ? data.xuid.get() : xuid;

  auto header_path = ResolvePackageHeaderPath(data.file_name(), used_xuid,
                                              data.title_id, data.content_type);
  auto parent_path = header_path.parent_path();

  std::error_code ec;
  if (!std::filesystem::exists(parent_path, ec)) {
    std::filesystem::create_directories(parent_path, ec);
    if (ec) {
      XELOGE("ContentManager: Failed to create header directory {}: {}",
             xe::path_to_utf8(parent_path), ec.message());
      return X_STATUS_ACCESS_DENIED;
    }
  }

  auto file = xe::filesystem::OpenFile(header_path, "wb");
  if (!file) {
    XELOGE("ContentManager: Failed to open header file for writing: {}",
           xe::path_to_utf8(header_path));
    return X_STATUS_ACCESS_DENIED;
  }
  const size_t written = fwrite(&data, 1, sizeof(XCONTENT_AGGREGATE_DATA), file);
  fclose(file);
  if (written != sizeof(XCONTENT_AGGREGATE_DATA)) {
    return X_STATUS_ACCESS_DENIED;
  }
  return X_STATUS_SUCCESS;
}

X_RESULT ContentManager::ReadContentHeaderFile(
    const std::string_view file_name, const uint64_t xuid,
    const uint32_t title_id, XContentType content_type,
    XCONTENT_AGGREGATE_DATA& data) const {
  auto header_file_path =
      ResolvePackageHeaderPath(file_name, xuid, title_id, content_type);
  constexpr uint32_t header_size = sizeof(XCONTENT_AGGREGATE_DATA);

  std::error_code ec;
  if (std::filesystem::exists(header_file_path, ec)) {
    auto file = xe::filesystem::OpenFile(header_file_path, "rb");
    if (!file) {
      return X_STATUS_ACCESS_DENIED;
    }

    std::array<uint8_t, header_size> buffer;

    auto file_size = std::filesystem::file_size(header_file_path, ec);
    if (ec || file_size < header_size) {
      fclose(file);
      return X_STATUS_END_OF_FILE;
    }

    size_t result = fread(buffer.data(), 1, header_size, file);
    if (result != header_size) {
      fclose(file);
      return X_STATUS_END_OF_FILE;
    }

    fclose(file);
    std::memcpy(&data, buffer.data(), buffer.size());
    return X_STATUS_SUCCESS;
  }
  return X_STATUS_NO_SUCH_FILE;
}

X_RESULT ContentManager::CreateContent(const std::string_view root_name,
                                       const uint64_t xuid,
                                       const XCONTENT_AGGREGATE_DATA& data) {
  auto global_lock = global_critical_region_.Acquire();

  if (open_packages_.count(string_key_insensitive(root_name))) {
    // Already content open with this root name.
    return X_ERROR_ALREADY_EXISTS;
  }

  auto package_path = ResolvePackagePath(xuid, data);
  std::error_code ec;
  if (std::filesystem::exists(package_path, ec)) {
    // Exists, must not!
    return X_ERROR_ALREADY_EXISTS;
  }

  if (!std::filesystem::create_directories(package_path, ec) || ec) {
    XELOGE("ContentManager: Failed to create package directory {}: {}",
           xe::path_to_utf8(package_path), ec.message());
    return X_ERROR_ACCESS_DENIED;
  }

  auto package = ResolvePackage(root_name, xuid, data);
  if (!package) {
    return X_ERROR_ACCESS_DENIED;
  }

  open_packages_.insert(
      {string_key_insensitive::create(root_name), package.release()});

  return X_ERROR_SUCCESS;
}

X_RESULT ContentManager::OpenContent(const std::string_view root_name,
                                     const uint64_t xuid,
                                     const XCONTENT_AGGREGATE_DATA& data,
                                     uint32_t& content_license,
                                     const uint32_t disc_number) {
  auto global_lock = global_critical_region_.Acquire();

  if (open_packages_.count(string_key_insensitive(root_name))) {
    // Already content open with this root name.
    return X_ERROR_ALREADY_EXISTS;
  }

  // Open package.
  auto package = ResolvePackage(root_name, xuid, data, disc_number);
  if (!package) {
    // Does not exist, must be created.
    return X_ERROR_FILE_NOT_FOUND;
  }

  package->LoadPackageLicenseMask(ResolvePackageHeaderPath(
      data.file_name(), xuid, kernel_state_->title_id(), data.content_type));

  content_license = package->GetPackageLicense();
  if (static_cast<uint32_t>(cvars::license_mask) > 0) {
    content_license |= cvars::license_mask;
  }

  // Check for SPA file in package. Check it only for DLCs
  if (data.content_type == XContentType::kMarketplaceContent) {
    std::string spa_path = fmt::format("{}:\\{}", root_name, kSpaFilename);
    auto spa_update = kernel_state_->file_system()->ResolvePath(spa_path);
    if (spa_update) {
      UpdateSpaData(spa_update);
    }
  }

  open_packages_.insert(
      {string_key_insensitive::create(root_name), package.release()});

  return X_ERROR_SUCCESS;
}

X_RESULT ContentManager::OpenContentFile(const std::string_view root_name,
                                         vfs::Entry* package_entry,
                                         uint32_t& content_license) {
  auto global_lock = global_critical_region_.Acquire();

  if (open_packages_.count(string_key_insensitive(root_name))) {
    return X_ERROR_ALREADY_EXISTS;
  }

  // A package file on the host mounts from its host path; one inside another
  // device (a demo package on a disc) reads through that device.
  std::unique_ptr<ContentPackage> package;
  if (auto host_entry = dynamic_cast<vfs::HostPathEntry*>(package_entry)) {
    package = std::make_unique<ContentPackage>(
        kernel_state_, root_name, XCONTENT_AGGREGATE_DATA(),
        host_entry->host_path());
  } else {
    package = std::make_unique<ContentPackage>(
        kernel_state_, root_name, XCONTENT_AGGREGATE_DATA(), package_entry);
  }
  if (!package->is_mounted()) {
    return X_ERROR_FUNCTION_FAILED;
  }
  package->set_source_file(package_entry);
  content_license = package->GetPackageLicense();
  if (static_cast<uint32_t>(cvars::license_mask) > 0) {
    content_license |= cvars::license_mask;
  }
  XELOGI("Content: {} is opened from file {}", root_name,
         package_entry->absolute_path());

  open_packages_.insert(
      {string_key_insensitive::create(root_name), package.release()});
  return X_ERROR_SUCCESS;
}

vfs::Entry* ContentManager::FindOpenedContentFile(
    const std::string_view root_name) {
  auto global_lock = global_critical_region_.Acquire();
  auto it = open_packages_.find(string_key_insensitive(root_name));
  return it == open_packages_.end() ? nullptr : it->second->source_file();
}

X_RESULT ContentManager::CloseContent(const std::string_view root_name) {
  auto global_lock = global_critical_region_.Acquire();

  // 415607D6 - Uses XamContentCreate with name "save", but XamContentClose with
  // "SAVE".
  auto it = open_packages_.find(string_key_insensitive(root_name));
  if (it == open_packages_.end()) {
    return X_ERROR_FILE_NOT_FOUND;
  }
  auto package = it->second;
  CloseOpenedFilesFromContent(*package);

  open_packages_.erase(it);
  delete package;

  return X_ERROR_SUCCESS;
}

X_RESULT ContentManager::GetContentThumbnail(
    const uint64_t xuid, const XCONTENT_AGGREGATE_DATA& data,
    std::vector<uint8_t>* buffer) {
  auto global_lock = global_critical_region_.Acquire();

  auto package_path = ResolvePackagePath(xuid, data);
  auto thumb_path = package_path / kThumbnailFileName;
  std::error_code ec;
  if (cvars::content_thumbnail_beside_header) {
    // Thumbnails set by this build; packages from earlier builds keep theirs
    // inside the package.
    auto side_path = ResolvePackageThumbnailPath(xuid, data);
    if (std::filesystem::exists(side_path, ec)) {
      thumb_path = side_path;
    }
  }
  if (std::filesystem::exists(thumb_path, ec)) {
    auto file = xe::filesystem::OpenFile(thumb_path, "rb");
    if (!file) {
      return X_ERROR_ACCESS_DENIED;
    }
    size_t file_len = std::filesystem::file_size(thumb_path, ec);
    if (ec) {
      fclose(file);
      return X_ERROR_ACCESS_DENIED;
    }
    buffer->resize(file_len);
    const size_t read =
        fread(const_cast<uint8_t*>(buffer->data()), 1, buffer->size(), file);
    fclose(file);
    buffer->resize(read);
    return X_ERROR_SUCCESS;
  } else {
    return X_ERROR_FILE_NOT_FOUND;
  }
}

X_RESULT ContentManager::SetContentThumbnail(
    const uint64_t xuid, const XCONTENT_AGGREGATE_DATA& data,
    std::vector<uint8_t> buffer) {
  auto global_lock = global_critical_region_.Acquire();
  auto package_path = ResolvePackagePath(xuid, data);
  std::error_code ec;
  std::filesystem::create_directories(package_path, ec);
  if (std::filesystem::exists(package_path, ec)) {
    auto thumb_path = package_path / kThumbnailFileName;
    if (cvars::content_thumbnail_beside_header) {
      thumb_path = ResolvePackageThumbnailPath(xuid, data);
      std::filesystem::create_directories(thumb_path.parent_path(), ec);
    }
    auto file = xe::filesystem::OpenFile(thumb_path, "wb");
    if (!file) {
      return X_ERROR_ACCESS_DENIED;
    }
    fwrite(buffer.data(), 1, buffer.size(), file);
    fclose(file);
    return X_ERROR_SUCCESS;
  } else {
    return X_ERROR_FILE_NOT_FOUND;
  }
}

X_RESULT ContentManager::DeleteContent(const uint64_t xuid,
                                       const XCONTENT_AGGREGATE_DATA& data) {
  auto global_lock = global_critical_region_.Acquire();

  if (IsContentOpen(data)) {
    // TODO(Gliniak): Get real error code for this case.
    return X_ERROR_ACCESS_DENIED;
  }

  auto package_path = ResolvePackagePath(xuid, data);
  if (cvars::content_thumbnail_beside_header) {
    std::error_code ec;
    std::filesystem::remove(ResolvePackageThumbnailPath(xuid, data), ec);
  }
  std::error_code ec;
  const auto removed = std::filesystem::remove_all(package_path, ec);
  if (ec) {
    XELOGE("ContentManager: Failed to delete {}: {}",
           xe::path_to_utf8(package_path), ec.message());
    return X_ERROR_ACCESS_DENIED;
  }
  if (removed > 0) {
    return X_ERROR_SUCCESS;
  } else {
    return X_ERROR_FILE_NOT_FOUND;
  }
}

std::filesystem::path ContentManager::ResolveGameUserContentPath(
    const uint64_t xuid) {
  auto xuid_str = fmt::format("{:016X}", xuid);
  auto title_id = fmt::format("{:08X}", kernel_state_->title_id());

  return root_path_ / xuid_str / kDashboardStringID / "00010000" / xuid_str /
         title_id;
}

bool ContentManager::IsContentOpen(const XCONTENT_AGGREGATE_DATA& data) const {
  return std::any_of(
      open_packages_.cbegin(), open_packages_.cend(),
      [data](std::pair<string_key_insensitive, ContentPackage*> content) {
        return data == content.second->GetPackageContentData();
      });
}

void ContentManager::CloseOpenedFilesFromContent(
    const ContentPackage& package) {
  // TODO(Gliniak): Cleanup this code to care only about handles
  // related to provided content
  const std::vector<object_ref<XFile>> all_files_handles =
      kernel_state_->object_table()->GetObjectsByType<XFile>(
          XObject::Type::File);

  for (const object_ref<XFile>& file : all_files_handles) {
    std::string file_path = file->entry()->absolute_path();
    bool is_file_inside_content =
        utf8::starts_with(file_path, package.device_path());

    if (is_file_inside_content) {
      file->ReleaseHandle();
    }
  }
}

uint64_t ContentManager::GetContentTotalSpace() const {
  std::error_code ec;
  const auto drive_stats = std::filesystem::space(root_path_, ec);
  if (ec) {
    XELOGW("{}: {} (:08X)", __func__, ec.message(), ec.value());
    return 0;
  }

  return drive_stats.capacity;
}

uint64_t ContentManager::GetContentFreeSpace() const {
  std::error_code ec;
  const auto drive_stats = std::filesystem::space(root_path_, ec);
  if (ec) {
    XELOGW("{}: {} (:08X)", __func__, ec.message(), ec.value());
    return 0;
  }

  return drive_stats.free;
}

bool ContentManager::UpdateSpaData(vfs::Entry* spa_file_update) {
  vfs::File* file;
  if (spa_file_update->Open(vfs::FileAccess::kFileReadData, &file) !=
      X_STATUS_SUCCESS) {
    return false;
  }

  std::vector<uint8_t> data(spa_file_update->size());

  size_t read_bytes = 0;
  if (file->ReadSync(std::span<uint8_t>(data.data(), spa_file_update->size()),
                     0, &read_bytes) != X_STATUS_SUCCESS) {
    return false;
  }

  xam::SpaInfo new_spa_data(std::span<uint8_t>(data.data(), data.size()));
  kernel_state_->xam_state()->LoadSpaInfo(&new_spa_data);
  kernel_state_->emulator()->game_info_database()->Update(&new_spa_data);
  return true;
}

}  // namespace xam
}  // namespace kernel
}  // namespace xe
