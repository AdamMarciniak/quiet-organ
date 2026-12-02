#pragma once
#include "engine.hpp"
#include <memory>
namespace qo {
std::unique_ptr<Organ> loadManifest(const std::string& path, size_t budget = size_t(8) * 1024 * 1024 * 1024);
}
