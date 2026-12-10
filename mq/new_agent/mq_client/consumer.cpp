#include <algorithm>
#include <cctype>
#include <csignal>
#include <chrono>
#include <ctime>
#include <cstdio>
#include <fstream>
#include <iostream>
#include <map>
#include <set>
#include <string>
#include <thread>
#include <vector>

#include "document.h"
#include "platform.h"
#include <librdkafka/rdkafka.h>

#ifdef _WIN32
#include <windows.h>
#endif

namespace {
volatile std::sig_atomic_t g_running = 1;

#ifdef _WIN32
BOOL WINAPI handle_console_signal(DWORD type) {
  if (type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT || type == CTRL_CLOSE_EVENT ||
      type == CTRL_LOGOFF_EVENT || type == CTRL_SHUTDOWN_EVENT) {
    g_running = 0;
    return TRUE;
  }
  return FALSE;
}
#else
void handle_signal(int) { g_running = 0; }
#endif

std::string lowercase(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(), ::tolower);
  return s;
}

std::string trim(const std::string& s) {
  std::size_t start = 0;
  while (start < s.size() && std::isspace(static_cast<unsigned char>(s[start]))) {
    ++start;
  }
  std::size_t end = s.size();
  while (end > start && std::isspace(static_cast<unsigned char>(s[end - 1]))) {
    --end;
  }
  return s.substr(start, end - start);
}

std::string json_escape(const std::string& s) {
  std::string out;
  out.reserve(s.size() + 16);
  for (std::size_t i = 0; i < s.size(); ++i) {
    const unsigned char ch = static_cast<unsigned char>(s[i]);
    switch (ch) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\b': out += "\\b"; break;
      case '\f': out += "\\f"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (ch < 0x20) {
          char buf[7];
          std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned int>(ch));
          out += buf;
        } else {
          out += static_cast<char>(ch);
        }
        break;
    }
  }
  return out;
}

std::string base64_encode(const std::string& input) {
  static const char kTable[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve(((input.size() + 2) / 3) * 4);

  std::size_t i = 0;
  while (i + 3 <= input.size()) {
    const unsigned char b0 = static_cast<unsigned char>(input[i++]);
    const unsigned char b1 = static_cast<unsigned char>(input[i++]);
    const unsigned char b2 = static_cast<unsigned char>(input[i++]);
    out.push_back(kTable[(b0 >> 2) & 0x3F]);
    out.push_back(kTable[((b0 & 0x03) << 4) | ((b1 >> 4) & 0x0F)]);
    out.push_back(kTable[((b1 & 0x0F) << 2) | ((b2 >> 6) & 0x03)]);
    out.push_back(kTable[b2 & 0x3F]);
  }

  const std::size_t remain = input.size() - i;
  if (remain == 1) {
    const unsigned char b0 = static_cast<unsigned char>(input[i]);
    out.push_back(kTable[(b0 >> 2) & 0x3F]);
    out.push_back(kTable[(b0 & 0x03) << 4]);
    out.push_back('=');
    out.push_back('=');
  } else if (remain == 2) {
    const unsigned char b0 = static_cast<unsigned char>(input[i]);
    const unsigned char b1 = static_cast<unsigned char>(input[i + 1]);
    out.push_back(kTable[(b0 >> 2) & 0x3F]);
    out.push_back(kTable[((b0 & 0x03) << 4) | ((b1 >> 4) & 0x0F)]);
    out.push_back(kTable[(b1 & 0x0F) << 2]);
    out.push_back('=');
  }

  return out;
}

std::string dirname_of(const std::string& path) {
  const std::size_t pos = path.find_last_of("/\\");
  if (pos == std::string::npos) {
    return std::string();
  }
  return path.substr(0, pos);
}

std::string basename_of(const std::string& path) {
  const std::size_t pos = path.find_last_of("/\\");
  if (pos == std::string::npos || pos + 1 >= path.size()) {
    return path;
  }
  return path.substr(pos + 1);
}

std::string extract_relative_after_module_repository(const std::string& location) {
  const std::string marker = "/module_repository/";
  std::size_t pos = location.find(marker);
  if (pos != std::string::npos) {
    return location.substr(pos + marker.size());
  }

  const std::string marker_no_slash = "/module_repository";
  pos = location.find(marker_no_slash);
  if (pos != std::string::npos) {
    std::size_t start = pos + marker_no_slash.size();
    if (start < location.size() && location[start] == '/') {
      ++start;
    }
    if (start < location.size()) {
      return location.substr(start);
    }
  }

  return std::string();
}

std::string extract_relative_after_resources(const std::string& location) {
  const std::string marker = "/resources/";
  std::size_t pos = location.find(marker);
  if (pos != std::string::npos) {
    return location.substr(pos + marker.size());
  }

  return std::string();
}

struct ModuleInfo {
  std::string name;
  std::string version;
  std::string executor;
  std::string location;
  std::string sha256sum;
  std::string format;
  std::string local_path;
};

struct ResourceInfo {
  std::string location;
  std::string local_path;
};

struct ActionTask {
  int id;
  int index;
  std::string module_name;
  std::string executor;
  std::vector<ResourceInfo> resources;
  std::vector<std::string> run;
};

struct FailureInfo {
  bool checksum_error;
  int64_t job_id;
  int action_id;
  std::string module_name;
  std::string module_version;
  std::string file_name;
  std::string expected_sha256;
};

struct CallbackInfo {
  std::string url;
  std::string file;
};

struct ParsedMessage {
  bool valid;
  bool target_match;
  bool is_cancel;
  int64_t job_id;
  std::vector<int> cancel_ids;
  std::map<std::string, ModuleInfo> modules;
  std::vector<ActionTask> actions;
  CallbackInfo callback;
};

struct JobState {
  int64_t job_id;
  int32_t partition;
  int64_t offset;
  std::map<std::string, ModuleInfo> modules;
  std::vector<ActionTask> actions;
  std::vector<int> stage_indexes;
  std::size_t stage_pos;
  bool stage_running;
  int stage_remaining;
  bool stage_failed;
  bool finished;
  bool commit_ready;
  bool checksum_error;
  FailureInfo fail_info;
  CallbackInfo callback;
  std::vector<int> failed_action_ids;
  std::set<int> awaiting_result_actions;
  std::set<int> resolved_action_ids;
};

struct PidMeta {
  int64_t job_id;
  int action_id;
};

struct ResultMessage {
  bool valid;
  bool target_match;
  int64_t job_id;
  int action_id;
  bool success;
};

enum CallbackDisposition {
  CALLBACK_FAILED = 0,
  CALLBACK_IMMEDIATE_SUCCESS = 1,
  CALLBACK_PENDING = 2
};

std::string agent_id_file_path() { return platform_zconverter_root() + "/.agent_id"; }

std::string resource_root_path() { return platform_zconverter_root() + "/resource"; }

std::string current_organization() {
#ifdef _WIN32
  return "windows";
#else
  return "linux";
#endif
}

std::string first_bootstrap_host(const std::string& brokers) {
  std::string first = brokers;
  const std::size_t comma = first.find(',');
  if (comma != std::string::npos) {
    first = first.substr(0, comma);
  }

  if (!first.empty() && first[0] == '[') {
    const std::size_t close = first.find(']');
    if (close != std::string::npos) {
      return first.substr(1, close - 1);
    }
  }

  const std::size_t colon = first.rfind(':');
  if (colon != std::string::npos && first.find(':') == colon) {
    return first.substr(0, colon);
  }
  return first;
}

std::string register_url_from_brokers(const std::string& brokers, int api_port) {
  const std::string host = first_bootstrap_host(brokers);
  if (host.empty()) {
    return std::string();
  }
  return std::string("http://") + host + ":" + std::to_string(api_port) + "/api/v1/agents/register";
}

std::string unregister_url_from_brokers(const std::string& brokers, int api_port) {
  const std::string host = first_bootstrap_host(brokers);
  if (host.empty()) {
    return std::string();
  }
  return std::string("http://") + host + ":" + std::to_string(api_port) + "/api/v1/agents/unregister";
}

bool register_agent_rest(const std::string& brokers, int api_port, const std::string& agent_id) {
  const std::string url = register_url_from_brokers(brokers, api_port);
  const std::string hostname = platform_hostname();
  const std::string organization = current_organization();
  if (url.empty() || hostname.empty() || organization.empty()) {
    return false;
  }

  const std::vector<std::string> ip_addresses = platform_ip_addresses();
  std::string private_ips_json = "[";
  for (std::size_t i = 0; i < ip_addresses.size(); ++i) {
    if (i > 0) {
      private_ips_json += ",";
    }
    private_ips_json += "\"" + json_escape(ip_addresses[i]) + "\"";
  }
  private_ips_json += "]";

  const std::string payload =
      std::string("{\"agent_id\":\"") + agent_id +
      "\",\"hostname\":\"" + hostname +
      "\",\"organization\":\"" + organization +
      "\",\"private_ips\":" + private_ips_json + "}";
  return platform_http_post_json(url, payload);
}

bool unregister_agent_rest(const std::string& brokers, int api_port, const std::string& agent_id) {
  const std::string url = unregister_url_from_brokers(brokers, api_port);
  if (url.empty()) {
    return false;
  }

  const std::string payload =
      std::string("{\"agent_id\":\"") + agent_id + "\"}";
  return platform_http_post_json(url, payload);
}

bool read_text_file(const std::string& path, std::string* content_out) {
  if (content_out == NULL || !platform_file_exists(path)) {
    return false;
  }

  std::ifstream in(path.c_str(), std::ios::in | std::ios::binary);
  if (!in.good()) {
    return false;
  }

  std::string content;
  in.seekg(0, std::ios::end);
  const std::streamoff size = in.tellg();
  if (size > 0) {
    content.resize(static_cast<std::size_t>(size));
    in.seekg(0, std::ios::beg);
    in.read(&content[0], size);
  }
  if (!in.good() && !in.eof()) {
    return false;
  }

  *content_out = content;
  return true;
}

const ActionTask* find_action_by_id(const JobState& job, int action_id) {
  for (std::size_t i = 0; i < job.actions.size(); ++i) {
    if (job.actions[i].id == action_id) {
      return &job.actions[i];
    }
  }
  return NULL;
}

std::string callback_payload_for_action(const JobState& job,
                                        const std::string& agent_id,
                                        int action_id,
                                        bool success) {
  std::string payload =
      std::string("{\"id\":") + std::to_string(job.job_id) +
      ",\"agent_id\":\"" + json_escape(agent_id) + "\"" +
      ",\"action_id\":" + std::to_string(action_id) +
      ",\"result\":\"" + (success ? "success" : "failed") + "\"";

  if (!success) {
    payload += "}";
    return payload;
  }

  if (!job.callback.file.empty()) {
    std::string content;
    if (read_text_file(job.callback.file, &content)) {
      payload += ",\"content\":\"" + json_escape(content) + "\"";
      const ActionTask* action = find_action_by_id(job, action_id);
      if (action != NULL) {
        const std::map<std::string, ModuleInfo>::const_iterator mit = job.modules.find(action->module_name);
        if (mit != job.modules.end() && !mit->second.format.empty()) {
          payload += ",\"format\":\"" + json_escape(mit->second.format) + "\"";
        }
      }
    } else {
      std::cerr << "job_id=" << job.job_id << " callback file not found or unreadable: "
                << job.callback.file << "\n";
    }
  }

  payload += "}";
  return payload;
}

CallbackDisposition notify_action_callback(const JobState& job,
                                           const std::string& agent_id,
                                           int action_id,
                                           bool success) {
  if (job.callback.url.empty()) {
    return CALLBACK_IMMEDIATE_SUCCESS;
  }

  const std::string payload = callback_payload_for_action(job, agent_id, action_id, success);
  int status_code = 0;
  if (!platform_http_post_json_status(job.callback.url, payload, &status_code)) {
    std::cerr << "job_id=" << job.job_id
              << " action_id=" << action_id
              << " callback failed";
    if (status_code > 0) {
      std::cerr << " status=" << status_code;
    }
    std::cerr << ": " << job.callback.url << "\n";
    return CALLBACK_FAILED;
  }

  std::cout << "job_id=" << job.job_id
            << " action_id=" << action_id
            << " callback delivered status=" << status_code << "\n";

  if (status_code == 202) {
    return CALLBACK_PENDING;
  }
  if (status_code == 200) {
    return CALLBACK_IMMEDIATE_SUCCESS;
  }
  return CALLBACK_FAILED;
}

bool load_persisted_agent_id(std::string* agent_id_out) {
  if (agent_id_out == NULL) {
    return false;
  }

  const std::string path = agent_id_file_path();
  if (!platform_file_exists(path)) {
    return false;
  }

  std::ifstream in(path.c_str(), std::ios::in | std::ios::binary);
  if (!in.good()) {
    return false;
  }

  std::string value;
  std::getline(in, value);
  value = trim(value);
  if (value.empty()) {
    return false;
  }

  *agent_id_out = value;
  return true;
}

bool persist_agent_id(const std::string& agent_id) {
  const std::string path = agent_id_file_path();
  const std::string dir = dirname_of(path);
  if (dir.empty() || !platform_ensure_dir(dir)) {
    return false;
  }

  std::ofstream out(path.c_str(), std::ios::out | std::ios::binary | std::ios::trunc);
  if (!out.good()) {
    return false;
  }
  out << agent_id << "\n";
  return out.good();
}

bool prepare_module_file(ModuleInfo* module, FailureInfo* fail_info) {
  if (module == NULL) {
    return false;
  }

  const std::string rel = extract_relative_after_module_repository(module->location);
  if (rel.empty() || rel.find("..") != std::string::npos) {
    std::cerr << "invalid module location: " << module->location << "\n";
    return false;
  }

  const std::string local_path = platform_zconverter_root() + "/" + rel;
  const std::string local_dir = dirname_of(local_path);
  if (local_dir.empty() || !platform_ensure_dir(local_dir)) {
    std::cerr << "failed to create local dir: " << local_dir << "\n";
    return false;
  }

  const std::string expected = lowercase(module->sha256sum);
  bool need_download = true;
  if (platform_file_exists(local_path)) {
    std::string current_hash;
    if (platform_sha256sum_file(local_path, &current_hash) && current_hash == expected) {
      need_download = false;
    } else {
      const std::string backup_path = local_path + "." + platform_timestamp_suffix() + ".bk";
      if (!platform_move_file(local_path, backup_path)) {
        std::cerr << "failed to backup existing module: " << local_path << "\n";
        return false;
      }
    }
  }

  if (need_download) {
    const int kMaxRetries = 5;
    bool downloaded_ok = false;
    for (int attempt = 1; attempt <= kMaxRetries; ++attempt) {
      if (!platform_download_file(module->location, local_path)) {
        platform_remove_file(local_path);
        continue;
      }

      std::string downloaded_hash;
      if (platform_sha256sum_file(local_path, &downloaded_hash) && downloaded_hash == expected) {
        downloaded_ok = true;
        break;
      }

      platform_remove_file(local_path);
    }

    if (!downloaded_ok) {
      if (fail_info != NULL) {
        fail_info->checksum_error = true;
        fail_info->module_name = module->name;
        fail_info->module_version = module->version;
        fail_info->file_name = basename_of(local_path);
        fail_info->expected_sha256 = module->sha256sum;
      }
      return false;
    }
  }

  if (!platform_set_executable(local_path)) {
    std::cerr << "failed to set executable permission: " << local_path << "\n";
    return false;
  }

  module->local_path = local_path;
  return true;
}

std::string strip_query_and_fragment(const std::string& s) {
  std::size_t end = s.find_first_of("?#");
  if (end == std::string::npos) {
    return s;
  }
  return s.substr(0, end);
}

bool prepare_action_resources(ActionTask* action) {
  if (action == NULL) {
    return false;
  }

  for (std::size_t i = 0; i < action->resources.size(); ++i) {
    ResourceInfo& resource = action->resources[i];
    // Resources served from the dedicated /resources endpoint retain only the
    // path below that endpoint.  Keep the old module_repository layout as a
    // fallback for jobs that were already issued with the legacy URLs.
    std::string relative = extract_relative_after_resources(resource.location);
    if (relative.empty()) {
      relative = extract_relative_after_module_repository(resource.location);
    }
    if (relative.empty()) {
      relative = basename_of(strip_query_and_fragment(resource.location));
    }
    if (relative.empty() || relative.find("..") != std::string::npos) {
      std::cerr << "invalid resource location: " << resource.location << "\n";
      return false;
    }

    const std::string local_path = resource_root_path() + "/" + relative;
    const std::string local_dir = dirname_of(local_path);
    if (local_dir.empty() || !platform_ensure_dir(local_dir)) {
      std::cerr << "failed to create resource dir: " << local_dir << "\n";
      return false;
    }

    platform_remove_file(local_path);
    if (!platform_download_file(resource.location, local_path)) {
      platform_remove_file(local_path);
      std::cerr << "failed to download resource: " << resource.location << "\n";
      return false;
    }

    resource.local_path = local_path;
  }

  return true;
}

void collect_stage_indexes(const std::vector<ActionTask>& actions, std::vector<int>* out) {
  out->clear();
  std::set<int> uniq;
  for (std::size_t i = 0; i < actions.size(); ++i) {
    uniq.insert(actions[i].index);
  }
  for (std::set<int>::iterator it = uniq.begin(); it != uniq.end(); ++it) {
    out->push_back(*it);
  }
}

ParsedMessage parse_message(const std::string& payload, const std::string& agent_id) {
  ParsedMessage pm;
  pm.valid = false;
  pm.target_match = false;
  pm.is_cancel = false;
  pm.job_id = -1;

  rapidjson::Document doc;
  doc.Parse(payload.c_str());
  if (doc.HasParseError() || !doc.IsObject()) {
    return pm;
  }

  if (!doc.HasMember("id") || !doc["id"].IsInt64()) {
    return pm;
  }
  pm.job_id = doc["id"].GetInt64();

  if (doc.HasMember("version") && !doc["version"].IsString()) {
    return pm;
  }

  if (!doc.HasMember("target_agent_id") || !doc["target_agent_id"].IsString()) {
    return pm;
  }
  pm.target_match = (agent_id == doc["target_agent_id"].GetString());

  if (doc.HasMember("cancel_ids")) {
    if (!doc["cancel_ids"].IsArray()) {
      return pm;
    }
    pm.is_cancel = true;
    const rapidjson::Value& cancel_ids = doc["cancel_ids"];
    for (rapidjson::SizeType i = 0; i < cancel_ids.Size(); ++i) {
      if (cancel_ids[i].IsInt()) {
        pm.cancel_ids.push_back(cancel_ids[i].GetInt());
      }
    }
    pm.valid = true;
    return pm;
  }

  if (!doc.HasMember("module") || !doc["module"].IsArray()) {
    return pm;
  }
  if (!doc.HasMember("action") || !doc["action"].IsArray()) {
    return pm;
  }

  if (doc.HasMember("callback")) {
    const rapidjson::Value& callback = doc["callback"];
    if (!callback.IsObject()) {
      return pm;
    }
    if (!callback.HasMember("url") || !callback["url"].IsString()) {
      return pm;
    }
    pm.callback.url = callback["url"].GetString();
    if (callback.HasMember("file")) {
      if (!callback["file"].IsString()) {
        return pm;
      }
      pm.callback.file = callback["file"].GetString();
    }
  }

  const rapidjson::Value& modules = doc["module"];
  for (rapidjson::SizeType i = 0; i < modules.Size(); ++i) {
    const rapidjson::Value& v = modules[i];
    if (!v.IsObject()) {
      return pm;
    }
    if (!v.HasMember("name") || !v["name"].IsString()) {
      return pm;
    }
    if (!v.HasMember("version") || !v["version"].IsString()) {
      return pm;
    }
    if (v.HasMember("format") && !v["format"].IsString()) {
      return pm;
    }

    ModuleInfo m;
    m.name = v["name"].GetString();
    m.version = v["version"].GetString();
    m.executor = "agent";
    if (v.HasMember("executor")) {
      if (!v["executor"].IsString()) {
        return pm;
      }
      m.executor = lowercase(v["executor"].GetString());
    }
    if (m.executor != "agent" && m.executor != "server") {
      return pm;
    }
    if (m.executor == "agent") {
      if (!v.HasMember("location") || !v["location"].IsString()) {
        return pm;
      }
      if (!v.HasMember("sha256sum") || !v["sha256sum"].IsString()) {
        return pm;
      }
      m.location = v["location"].GetString();
      m.sha256sum = v["sha256sum"].GetString();
    }
    if (v.HasMember("format")) {
      m.format = v["format"].GetString();
    }
    pm.modules[m.name] = m;
  }

  const rapidjson::Value& actions = doc["action"];
  for (rapidjson::SizeType i = 0; i < actions.Size(); ++i) {
    const rapidjson::Value& v = actions[i];
    if (!v.IsObject()) {
      return pm;
    }
    if (!v.HasMember("index") || !v["index"].IsInt()) {
      return pm;
    }
    if (!v.HasMember("id") || !v["id"].IsInt()) {
      return pm;
    }
    if (!v.HasMember("module_name") || !v["module_name"].IsString()) {
      return pm;
    }
    const std::string module_name = v["module_name"].GetString();
    if (pm.modules.find(module_name) == pm.modules.end()) {
      std::cerr << "unknown module_name: " << module_name << "\n";
      return pm;
    }

    ActionTask a;
    a.index = v["index"].GetInt();
    a.id = v["id"].GetInt();
    a.module_name = module_name;
    a.executor = pm.modules[module_name].executor;
    if (v.HasMember("executor")) {
      if (!v["executor"].IsString()) {
        return pm;
      }
      a.executor = lowercase(v["executor"].GetString());
      if (a.executor != pm.modules[module_name].executor) {
        std::cerr << "executor mismatch for module_name: " << module_name << "\n";
        return pm;
      }
    }

    if (v.HasMember("run")) {
      if (!v["run"].IsArray()) {
        return pm;
      }
      const rapidjson::Value& run = v["run"];
      for (rapidjson::SizeType j = 0; j < run.Size(); ++j) {
        if (run[j].IsString()) {
          a.run.push_back(run[j].GetString());
        }
      }
    }

    if (v.HasMember("resources")) {
      if (!v["resources"].IsArray()) {
        return pm;
      }
      const rapidjson::Value& resources = v["resources"];
      for (rapidjson::SizeType j = 0; j < resources.Size(); ++j) {
        const rapidjson::Value& resource = resources[j];
        if (!resource.IsObject()) {
          return pm;
        }
        if (!resource.HasMember("location") || !resource["location"].IsString()) {
          return pm;
        }
        ResourceInfo info;
        info.location = resource["location"].GetString();
        a.resources.push_back(info);
      }
    }

    pm.actions.push_back(a);
  }

  if (pm.actions.empty()) {
    return pm;
  }

  pm.valid = true;
  return pm;
}

ResultMessage parse_result_message(const std::string& payload, const std::string& agent_id) {
  ResultMessage rm;
  rm.valid = false;
  rm.target_match = false;
  rm.job_id = -1;
  rm.action_id = -1;
  rm.success = false;

  rapidjson::Document doc;
  doc.Parse(payload.c_str());
  if (doc.HasParseError() || !doc.IsObject()) {
    return rm;
  }

  if (!doc.HasMember("job_id") || !doc["job_id"].IsInt64()) {
    return rm;
  }
  if (!doc.HasMember("action_id") || !doc["action_id"].IsInt()) {
    return rm;
  }
  if (!doc.HasMember("agent_id") || !doc["agent_id"].IsString()) {
    return rm;
  }
  if (!doc.HasMember("result") || !doc["result"].IsString()) {
    return rm;
  }

  rm.job_id = doc["job_id"].GetInt64();
  rm.action_id = doc["action_id"].GetInt();
  rm.target_match = (agent_id == doc["agent_id"].GetString());

  const std::string normalized_result = lowercase(doc["result"].GetString());
  if (normalized_result == "success") {
    rm.success = true;
  } else if (normalized_result == "failed") {
    rm.success = false;
  } else {
    return rm;
  }

  rm.valid = true;
  return rm;
}

rd_kafka_t* create_producer(const std::string& brokers) {
  char errstr[512];
  rd_kafka_conf_t* conf = rd_kafka_conf_new();
  if (rd_kafka_conf_set(conf, "bootstrap.servers", brokers.c_str(), errstr, sizeof(errstr)) != RD_KAFKA_CONF_OK) {
    rd_kafka_conf_destroy(conf);
    return NULL;
  }
  rd_kafka_t* producer = rd_kafka_new(RD_KAFKA_PRODUCER, conf, errstr, sizeof(errstr));
  if (producer == NULL) {
    rd_kafka_conf_destroy(conf);
  }
  return producer;
}

bool publish_checksum_error(rd_kafka_t* producer,
                            const std::string& topic,
                            int64_t job_id,
                            int action_id,
                            const FailureInfo& info) {
  if (producer == NULL) {
    return false;
  }

  std::string payload =
      std::string("{\"job_id\":") + std::to_string(job_id) +
      ",\"action_id\":" + std::to_string(action_id) +
      ",\"module_name\":\"" + info.module_name +
      "\",\"module_version\":\"" + info.module_version +
      "\",\"file\":\"" + info.file_name +
      "\",\"expected_sha256\":\"" + info.expected_sha256 +
      "\",\"error\":\"checksum_mismatch\"}";

  const std::string key = std::to_string(job_id);
  rd_kafka_resp_err_t err = rd_kafka_producev(
      producer,
      RD_KAFKA_V_TOPIC(topic.c_str()),
      RD_KAFKA_V_MSGFLAGS(RD_KAFKA_MSG_F_COPY),
      RD_KAFKA_V_KEY(const_cast<char*>(key.data()), key.size()),
      RD_KAFKA_V_VALUE(const_cast<char*>(payload.data()), payload.size()),
      RD_KAFKA_V_END);

  if (err != RD_KAFKA_RESP_ERR_NO_ERROR) {
    std::cerr << "Failed to produce checksum error: " << rd_kafka_err2str(err) << "\n";
    return false;
  }

  rd_kafka_flush(producer, 3000);
  return true;
}

bool publish_heartbeat(rd_kafka_t* producer, const std::string& topic, const std::string& agent_id) {
  if (producer == NULL) {
    return false;
  }

  const std::string payload =
      std::string("{\"agent_id\":\"") + agent_id +
      "\",\"status\":\"connect\",\"ts\":" + std::to_string(std::time(NULL)) + "}";

  rd_kafka_resp_err_t err = rd_kafka_producev(
      producer,
      RD_KAFKA_V_TOPIC(topic.c_str()),
      RD_KAFKA_V_MSGFLAGS(RD_KAFKA_MSG_F_COPY),
      RD_KAFKA_V_KEY(const_cast<char*>(agent_id.data()), agent_id.size()),
      RD_KAFKA_V_VALUE(const_cast<char*>(payload.data()), payload.size()),
      RD_KAFKA_V_END);

  if (err != RD_KAFKA_RESP_ERR_NO_ERROR) {
    std::cerr << "Failed to produce heartbeat: " << rd_kafka_err2str(err) << "\n";
    return false;
  }

  rd_kafka_poll(producer, 0);
  return true;
}

bool publish_agent_log(rd_kafka_t* producer,
                       const std::string& topic,
                       const std::string& agent_id,
                       int64_t job_id,
                       int action_id,
                       const std::string& chunk) {
  if (producer == NULL || chunk.empty()) {
    return false;
  }

  const std::string normalized_chunk = platform_normalize_process_output(chunk);

  const std::string payload =
      std::string("{\"agent_id\":\"") + json_escape(agent_id) +
      "\",\"job_id\":" + std::to_string(job_id) +
      ",\"action_id\":" + std::to_string(action_id) +
      ",\"ts\":" + std::to_string(std::time(NULL)) +
      ",\"stream\":\"stdout\",\"log_b64\":\"" + base64_encode(normalized_chunk) + "\"}";

  rd_kafka_resp_err_t err = rd_kafka_producev(
      producer,
      RD_KAFKA_V_TOPIC(topic.c_str()),
      RD_KAFKA_V_MSGFLAGS(RD_KAFKA_MSG_F_COPY),
      RD_KAFKA_V_KEY(const_cast<char*>(agent_id.data()), agent_id.size()),
      RD_KAFKA_V_VALUE(const_cast<char*>(payload.data()), payload.size()),
      RD_KAFKA_V_END);

  if (err != RD_KAFKA_RESP_ERR_NO_ERROR) {
    std::cerr << "Failed to produce agent log: " << rd_kafka_err2str(err) << "\n";
    return false;
  }

  rd_kafka_poll(producer, 0);
  return true;
}

bool publish_server_task(rd_kafka_t* producer,
                         const std::string& topic,
                         const std::string& agent_id,
                         int64_t job_id,
                         const ActionTask& action) {
  if (producer == NULL) {
    return false;
  }

  const std::string payload =
      std::string("{\"agent_id\":\"") + json_escape(agent_id) +
      "\",\"job_id\":" + std::to_string(job_id) +
      ",\"action_id\":" + std::to_string(action.id) +
      ",\"module_name\":\"" + json_escape(action.module_name) + "\"}";

  rd_kafka_resp_err_t err = rd_kafka_producev(
      producer,
      RD_KAFKA_V_TOPIC(topic.c_str()),
      RD_KAFKA_V_MSGFLAGS(RD_KAFKA_MSG_F_COPY),
      RD_KAFKA_V_KEY(const_cast<char*>(agent_id.data()), agent_id.size()),
      RD_KAFKA_V_VALUE(const_cast<char*>(payload.data()), payload.size()),
      RD_KAFKA_V_END);

  if (err != RD_KAFKA_RESP_ERR_NO_ERROR) {
    std::cerr << "Failed to produce server task: " << rd_kafka_err2str(err) << "\n";
    return false;
  }

  rd_kafka_poll(producer, 0);
  return true;
}

void echo_agent_log(int64_t job_id, int action_id, const std::string& chunk) {
  if (chunk.empty()) {
    return;
  }

  const std::string normalized_chunk = platform_normalize_process_output(chunk);
  std::size_t start = 0;
  while (start < normalized_chunk.size()) {
    const std::size_t end = normalized_chunk.find('\n', start);
    const bool has_newline = (end != std::string::npos);
    const std::string line =
        normalized_chunk.substr(start, has_newline ? (end - start) : std::string::npos);

    std::cout << "[job_id=" << job_id
              << " action_id=" << action_id
              << "] " << line;
    if (has_newline) {
      std::cout << "\n";
      start = end + 1;
    } else {
      start = normalized_chunk.size();
    }
  }
  std::cout.flush();
}

bool publish_finish(rd_kafka_t* producer,
                    const std::string& topic,
                    const std::string& agent_id,
                    int64_t job_id,
                    const std::string& result) {
  if (producer == NULL) {
    return false;
  }

  const std::string payload =
      std::string("{\"agent_id\":\"") + json_escape(agent_id) +
      "\",\"job_id\":" + std::to_string(job_id) +
      ",\"result\":\"" + json_escape(result) + "\"}";

  rd_kafka_resp_err_t err = rd_kafka_producev(
      producer,
      RD_KAFKA_V_TOPIC(topic.c_str()),
      RD_KAFKA_V_MSGFLAGS(RD_KAFKA_MSG_F_COPY),
      RD_KAFKA_V_KEY(const_cast<char*>(agent_id.data()), agent_id.size()),
      RD_KAFKA_V_VALUE(const_cast<char*>(payload.data()), payload.size()),
      RD_KAFKA_V_END);

  if (err != RD_KAFKA_RESP_ERR_NO_ERROR) {
    std::cerr << "Failed to produce finish event: " << rd_kafka_err2str(err) << "\n";
    return false;
  }

  rd_kafka_poll(producer, 0);
  return true;
}

void commit_offset(rd_kafka_t* consumer, const std::string& topic, int32_t partition, int64_t offset, const char* reason) {
  rd_kafka_topic_partition_list_t* c = rd_kafka_topic_partition_list_new(1);
  rd_kafka_topic_partition_t* e = rd_kafka_topic_partition_list_add(c, topic.c_str(), partition);
  e->offset = offset + 1;
  rd_kafka_resp_err_t err = rd_kafka_commit(consumer, c, 0);
  if (err != RD_KAFKA_RESP_ERR_NO_ERROR) {
    std::cerr << "Commit failed (" << reason << ") partition=" << partition << " offset=" << offset
              << " err=" << rd_kafka_err2str(err) << "\n";
  }
  rd_kafka_topic_partition_list_destroy(c);
}

void cancel_by_ids(const std::vector<int>& ids, std::map<ProcessToken, PidMeta>* running_pids) {
  if (running_pids == NULL || ids.empty()) {
    return;
  }

  std::set<int> targets(ids.begin(), ids.end());
  for (std::map<ProcessToken, PidMeta>::iterator it = running_pids->begin(); it != running_pids->end(); ++it) {
    if (targets.find(it->second.action_id) != targets.end()) {
      platform_terminate_process(it->first);
    }
  }
}

void remember_failed_action(JobState* job, int action_id) {
  if (job == NULL) {
    return;
  }
  if (std::find(job->failed_action_ids.begin(), job->failed_action_ids.end(), action_id) ==
      job->failed_action_ids.end()) {
    job->failed_action_ids.push_back(action_id);
  }
}

bool launch_current_stage(JobState* job,
                          std::map<ProcessToken, PidMeta>* running_pids,
                          rd_kafka_t* producer,
                          const std::string& server_tasks_topic,
                          const std::string& agent_id) {
  if (job == NULL || running_pids == NULL) {
    return false;
  }

  if (job->stage_pos >= job->stage_indexes.size()) {
    job->finished = true;
    job->commit_ready = true;
    return true;
  }

  const int current_index = job->stage_indexes[job->stage_pos];
  std::vector<std::map<std::string, ModuleInfo>::iterator> stage_modules;
  std::vector<const ActionTask*> stage_actions;
  job->stage_failed = false;
  job->stage_remaining = 0;

  std::cout << "job_id=" << job->job_id << " index=" << current_index << " stage starting\n";

  for (std::size_t i = 0; i < job->actions.size(); ++i) {
    const ActionTask& action = job->actions[i];
    if (action.index != current_index) {
      continue;
    }

    std::map<std::string, ModuleInfo>::iterator mit = job->modules.find(action.module_name);
    if (mit == job->modules.end()) {
      std::cerr << "module not found: " << action.module_name << "\n";
      job->stage_failed = true;
      remember_failed_action(job, action.id);
      notify_action_callback(*job, agent_id, action.id, false);
      continue;
    }

    if (action.executor == "server") {
      if (!publish_server_task(producer, server_tasks_topic, agent_id, job->job_id, action)) {
        std::cerr << "failed to dispatch server action id: " << action.id << "\n";
        job->stage_failed = true;
        remember_failed_action(job, action.id);
        notify_action_callback(*job, agent_id, action.id, false);
        continue;
      }
      job->awaiting_result_actions.insert(action.id);
      ++job->stage_remaining;
      std::cout << "job_id=" << job->job_id
                << " index=" << current_index
                << " action_id=" << action.id
                << " module=" << action.module_name
                << " dispatched to server\n";
      continue;
    }

    if (!prepare_module_file(&mit->second, &job->fail_info)) {
      if (job->fail_info.checksum_error) {
        job->checksum_error = true;
        job->fail_info.job_id = job->job_id;
        job->fail_info.action_id = action.id;
        job->fail_info.module_name = action.module_name;
      }
      remember_failed_action(job, action.id);
      job->stage_failed = true;
      notify_action_callback(*job, agent_id, action.id, false);
      continue;
    }

    ActionTask* mutable_action = &job->actions[i];
    if (!prepare_action_resources(mutable_action)) {
      std::cerr << "failed to prepare resources for action id: " << action.id << "\n";
      remember_failed_action(job, action.id);
      job->stage_failed = true;
      notify_action_callback(*job, agent_id, action.id, false);
      continue;
    }

    stage_modules.push_back(mit);
    stage_actions.push_back(mutable_action);
  }

  if (stage_actions.empty() && job->stage_remaining == 0) {
    job->finished = true;
    job->commit_ready = true;
    return true;
  }

  int launched = job->stage_remaining;
  for (std::size_t i = 0; i < stage_actions.size(); ++i) {
    const ActionTask& action = *stage_actions[i];
    std::map<std::string, ModuleInfo>::iterator mit = stage_modules[i];
    std::cout << "job_id=" << job->job_id
              << " index=" << current_index
              << " action_id=" << action.id
              << " module=" << action.module_name
              << " starting\n";
    ProcessToken token = 0;
    if (!platform_spawn_process(mit->second.local_path, action.run, &token)) {
      std::cerr << "fork failed for action id: " << action.id << "\n";
      remember_failed_action(job, action.id);
      job->stage_failed = true;
      notify_action_callback(*job, agent_id, action.id, false);
      continue;
    }

    PidMeta meta;
    meta.job_id = job->job_id;
    meta.action_id = action.id;
    (*running_pids)[token] = meta;
    ++launched;
    ++job->stage_remaining;
  }

  if (launched == 0) {
    job->finished = true;
    job->commit_ready = true;
    return true;
  }

  job->stage_running = true;
  return true;
}

}  // namespace

int main(int argc, char** argv) {
#ifdef _WIN32
  SetConsoleCtrlHandler(handle_console_signal, TRUE);
#else
  std::signal(SIGINT, handle_signal);
  std::signal(SIGTERM, handle_signal);
#endif

  if (argc < 2 || argc > 7) {
    std::cerr << "Usage: " << argv[0]
              << " <bootstrap_servers> [group_id] [--api-port <port>] [--new-agent] [--unregister]\n";
    return 1;
  }

  const std::string brokers = argv[1];
  const std::string topic = "agent.tasks";
  const std::string checksum_topic = "agent.checksum";
  const std::string heartbeat_topic = "agent.heartbeat";
  const std::string logs_topic = "agent.logs";
  const std::string results_topic = "agent.results";
  const std::string finish_topic = "agent.finish";
  const std::string server_tasks_topic = "server.tasks";

  bool force_new_agent = false;
  bool unregister_only = false;
  std::string group_id_arg;
  int api_port = 8000;
  for (int i = 2; i < argc; ++i) {
    const std::string arg = argv[i];
    if (arg == "--new-agent") {
      force_new_agent = true;
    } else if (arg == "--unregister") {
      unregister_only = true;
    } else if (arg == "--api-port") {
      if (i + 1 >= argc) {
        std::cerr << "Missing value for --api-port\n";
        return 1;
      }
      api_port = std::atoi(argv[++i]);
      if (api_port <= 0 || api_port > 65535) {
        std::cerr << "Invalid --api-port value: " << argv[i] << "\n";
        return 1;
      }
    } else if (group_id_arg.empty()) {
      group_id_arg = arg;
    } else {
      std::cerr << "Unknown or duplicate argument: " << arg << "\n";
      std::cerr << "Usage: " << argv[0]
                << " <bootstrap_servers> [group_id] [--api-port <port>] [--new-agent] [--unregister]\n";
      return 1;
    }
  }

  if (force_new_agent && unregister_only) {
    std::cerr << "--new-agent and --unregister cannot be used together\n";
    return 1;
  }

  std::string agent_id;
  bool reused_agent_id = false;
  bool created_new_agent_id = false;

  if (unregister_only) {
    if (!load_persisted_agent_id(&agent_id)) {
      std::cerr << "No persisted .agent_id found for unregister\n";
      return 1;
    }
    if (!unregister_agent_rest(brokers, api_port, agent_id)) {
      std::cerr << "Failed to unregister agent via REST\n";
      return 1;
    }
    if (!platform_remove_file(agent_id_file_path())) {
      std::cerr << "Warning: failed to remove persisted .agent_id\n";
    }
    std::cout << "Agent unregistered: " << agent_id << "\n";
    return 0;
  }

  if (!force_new_agent && load_persisted_agent_id(&agent_id)) {
    reused_agent_id = true;
  } else {
    agent_id = platform_generate_uuid();
    created_new_agent_id = true;
  }

  if (created_new_agent_id && !register_agent_rest(brokers, api_port, agent_id)) {
    std::cerr << "Failed to register new agent via REST\n";
    return 1;
  }

  if (created_new_agent_id && !persist_agent_id(agent_id)) {
    unregister_agent_rest(brokers, api_port, agent_id);
    std::cerr << "Failed to persist agent id: " << agent_id_file_path() << "\n";
    return 1;
  }

  const std::string group_id = group_id_arg.empty() ? (agent_id + "_group") : group_id_arg;

  char errstr[512];
  rd_kafka_conf_t* conf = rd_kafka_conf_new();
  if (rd_kafka_conf_set(conf, "bootstrap.servers", brokers.c_str(), errstr, sizeof(errstr)) != RD_KAFKA_CONF_OK ||
      rd_kafka_conf_set(conf, "group.id", group_id.c_str(), errstr, sizeof(errstr)) != RD_KAFKA_CONF_OK ||
      rd_kafka_conf_set(conf, "enable.auto.commit", "false", errstr, sizeof(errstr)) != RD_KAFKA_CONF_OK ||
      rd_kafka_conf_set(conf, "auto.offset.reset", "latest", errstr, sizeof(errstr)) != RD_KAFKA_CONF_OK) {
    std::cerr << "Failed to set consumer config: " << errstr << "\n";
    rd_kafka_conf_destroy(conf);
    return 1;
  }

  rd_kafka_t* consumer = rd_kafka_new(RD_KAFKA_CONSUMER, conf, errstr, sizeof(errstr));
  if (consumer == NULL) {
    std::cerr << "Failed to create consumer: " << errstr << "\n";
    rd_kafka_conf_destroy(conf);
    return 1;
  }
  rd_kafka_poll_set_consumer(consumer);

  rd_kafka_topic_partition_list_t* topics = rd_kafka_topic_partition_list_new(2);
  rd_kafka_topic_partition_list_add(topics, topic.c_str(), RD_KAFKA_PARTITION_UA);
  rd_kafka_topic_partition_list_add(topics, results_topic.c_str(), RD_KAFKA_PARTITION_UA);
  rd_kafka_resp_err_t sub_err = rd_kafka_subscribe(consumer, topics);
  rd_kafka_topic_partition_list_destroy(topics);
  if (sub_err != RD_KAFKA_RESP_ERR_NO_ERROR) {
    std::cerr << "Failed to subscribe: " << rd_kafka_err2str(sub_err) << "\n";
    rd_kafka_destroy(consumer);
    return 1;
  }

  rd_kafka_t* producer = create_producer(brokers);

  std::cout << "Consumer started.\n"
            << "  brokers: " << brokers << "\n"
            << "  topic: " << topic << "\n"
            << "  group.id: " << group_id << "\n"
            << "  api.port: " << api_port << "\n"
            << "  AGENT_ID filter: " << agent_id << "\n"
            << "  agent_id source: " << (reused_agent_id ? "persisted" : "new") << "\n";

  std::map<int64_t, JobState> jobs;
  std::map<ProcessToken, PidMeta> running_pids;
  std::set<ProcessToken> exited_tokens;
  std::chrono::steady_clock::time_point last_heartbeat_at = std::chrono::steady_clock::now() - std::chrono::seconds(5);

  while (g_running) {
    if (producer != NULL) {
      const std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now();
      if (now - last_heartbeat_at >= std::chrono::seconds(5)) {
        publish_heartbeat(producer, heartbeat_topic, agent_id);
        last_heartbeat_at = now;
      }
      rd_kafka_poll(producer, 0);
    }

    std::vector<ProcessToken> release_tokens;
    for (std::map<ProcessToken, PidMeta>::iterator it = running_pids.begin(); it != running_pids.end(); ++it) {
      std::string chunk;
      bool stream_closed = false;
      platform_try_read_process_output(it->first, &chunk, &stream_closed);
      if (!chunk.empty()) {
        publish_agent_log(producer, logs_topic, agent_id, it->second.job_id, it->second.action_id, chunk);
        echo_agent_log(it->second.job_id, it->second.action_id, chunk);
      }
      if (stream_closed && exited_tokens.find(it->first) != exited_tokens.end()) {
        platform_release_process(it->first);
        release_tokens.push_back(it->first);
      }
    }
    for (std::size_t i = 0; i < release_tokens.size(); ++i) {
      exited_tokens.erase(release_tokens[i]);
      running_pids.erase(release_tokens[i]);
    }

    rd_kafka_message_t* msg = rd_kafka_consumer_poll(consumer, 200);
    if (msg != NULL) {
      if (msg->err == RD_KAFKA_RESP_ERR_NO_ERROR) {
        const char* payload_ptr = static_cast<const char*>(msg->payload);
        const std::string payload(payload_ptr, payload_ptr + msg->len);
        const std::string message_topic = rd_kafka_topic_name(msg->rkt);

        if (message_topic == results_topic) {
          ResultMessage rm = parse_result_message(payload, agent_id);
          if (!rm.valid) {
            commit_offset(consumer, results_topic, msg->partition, msg->offset, "invalid result message");
          } else if (!rm.target_match) {
            commit_offset(consumer, results_topic, msg->partition, msg->offset, "non-target result");
          } else {
            std::map<int64_t, JobState>::iterator job_it = jobs.find(rm.job_id);
            if (job_it != jobs.end()) {
              JobState& job = job_it->second;
              if (job.awaiting_result_actions.erase(rm.action_id) > 0 &&
                  job.resolved_action_ids.insert(rm.action_id).second) {
                if (!rm.success) {
                  job.stage_failed = true;
                  remember_failed_action(&job, rm.action_id);
                }
                if (job.stage_remaining > 0) {
                  --job.stage_remaining;
                }
                std::cout << "job_id=" << rm.job_id
                          << " action_id=" << rm.action_id
                          << " result topic received: " << (rm.success ? "success" : "failed") << "\n";
              }
            }
            commit_offset(consumer, results_topic, msg->partition, msg->offset, "result handled");
          }
        } else {
          ParsedMessage pm = parse_message(payload, agent_id);
          if (!pm.valid) {
            commit_offset(consumer, topic, msg->partition, msg->offset, "invalid message");
          } else if (!pm.target_match) {
            commit_offset(consumer, topic, msg->partition, msg->offset, "non-target message");
          } else if (pm.is_cancel) {
            cancel_by_ids(pm.cancel_ids, &running_pids);
            commit_offset(consumer, topic, msg->partition, msg->offset, "cancel handled");
          } else {
            if (jobs.find(pm.job_id) != jobs.end()) {
              std::cerr << "duplicate job id ignored: " << pm.job_id << "\n";
              commit_offset(consumer, topic, msg->partition, msg->offset, "duplicate job");
            } else {
              JobState j;
              j.job_id = pm.job_id;
              j.partition = msg->partition;
              j.offset = msg->offset;
              j.modules = pm.modules;
              j.actions = pm.actions;
              j.stage_pos = 0;
              j.stage_running = false;
              j.stage_remaining = 0;
              j.stage_failed = false;
              j.finished = false;
              j.commit_ready = false;
              j.checksum_error = false;
              j.fail_info.checksum_error = false;
              j.fail_info.job_id = pm.job_id;
              j.callback = pm.callback;
              collect_stage_indexes(j.actions, &j.stage_indexes);
              jobs[j.job_id] = j;
              std::cout << "job_id=" << pm.job_id << " accepted and starting\n";
            }
          }
        }
      } else if (msg->err != RD_KAFKA_RESP_ERR__PARTITION_EOF) {
        std::cerr << "Consume error: " << rd_kafka_message_errstr(msg) << "\n";
      }
      rd_kafka_message_destroy(msg);
    }

    for (;;) {
      ProcessExitInfo exit_info;
      if (!platform_try_wait_process(&exit_info)) {
        break;
      }

      std::map<ProcessToken, PidMeta>::iterator pmeta = running_pids.find(exit_info.token);
      if (pmeta == running_pids.end()) {
        continue;
      }

      std::map<int64_t, JobState>::iterator job_it = jobs.find(pmeta->second.job_id);
      if (job_it != jobs.end()) {
        JobState& job = job_it->second;
        if (!exit_info.success) {
          job.stage_failed = true;
          remember_failed_action(&job, pmeta->second.action_id);
          notify_action_callback(job, agent_id, pmeta->second.action_id, false);
          if (job.resolved_action_ids.insert(pmeta->second.action_id).second && job.stage_remaining > 0) {
            --job.stage_remaining;
          }
        } else {
          const CallbackDisposition disposition =
              notify_action_callback(job, agent_id, pmeta->second.action_id, true);
          if (disposition == CALLBACK_FAILED) {
            job.stage_failed = true;
            remember_failed_action(&job, pmeta->second.action_id);
            if (job.resolved_action_ids.insert(pmeta->second.action_id).second && job.stage_remaining > 0) {
              --job.stage_remaining;
            }
          } else if (disposition == CALLBACK_IMMEDIATE_SUCCESS) {
            if (job.resolved_action_ids.insert(pmeta->second.action_id).second && job.stage_remaining > 0) {
              --job.stage_remaining;
            }
          } else if (disposition == CALLBACK_PENDING) {
            job.awaiting_result_actions.insert(pmeta->second.action_id);
          }
        }
      }
      exited_tokens.insert(exit_info.token);
    }

    for (std::map<int64_t, JobState>::iterator it = jobs.begin(); it != jobs.end(); ++it) {
      JobState& job = it->second;
      if (job.finished) {
        continue;
      }

      if (job.stage_running && job.stage_remaining == 0) {
        job.stage_running = false;
        if (job.stage_failed) {
          job.finished = true;
          job.commit_ready = true;
        } else {
          ++job.stage_pos;
          if (job.stage_pos >= job.stage_indexes.size()) {
            job.finished = true;
            job.commit_ready = true;
          }
        }
      }

      if (!job.finished && !job.stage_running) {
        launch_current_stage(&job, &running_pids, producer, server_tasks_topic, agent_id);
      }
    }

    std::vector<int64_t> to_erase;
    for (std::map<int64_t, JobState>::iterator it = jobs.begin(); it != jobs.end(); ++it) {
      JobState& job = it->second;
      if (!job.finished) {
        continue;
      }

      if (job.commit_ready) {
        const std::string final_result =
            (job.stage_failed || job.checksum_error || job.fail_info.checksum_error) ? "failed" : "success";
        publish_finish(producer, finish_topic, agent_id, job.job_id, final_result);
        if (job.checksum_error || job.fail_info.checksum_error) {
          publish_checksum_error(producer, checksum_topic, job.job_id, job.fail_info.action_id, job.fail_info);
        }
        commit_offset(consumer, topic, job.partition, job.offset, "job finished");
      }

      to_erase.push_back(job.job_id);
    }

    for (std::size_t i = 0; i < to_erase.size(); ++i) {
      jobs.erase(to_erase[i]);
    }
  }

  for (std::map<ProcessToken, PidMeta>::iterator it = running_pids.begin(); it != running_pids.end(); ++it) {
    platform_terminate_process(it->first);
  }

  for (int i = 0; i < 50 && !running_pids.empty(); ++i) {
    for (;;) {
      ProcessExitInfo exit_info;
      if (!platform_try_wait_process(&exit_info)) {
        break;
      }
      exited_tokens.insert(exit_info.token);
    }

    std::vector<ProcessToken> release_tokens_shutdown;
    for (std::map<ProcessToken, PidMeta>::iterator it = running_pids.begin(); it != running_pids.end(); ++it) {
      std::string chunk;
      bool stream_closed = false;
      platform_try_read_process_output(it->first, &chunk, &stream_closed);
      if (!chunk.empty()) {
        publish_agent_log(producer, logs_topic, agent_id, it->second.job_id, it->second.action_id, chunk);
        echo_agent_log(it->second.job_id, it->second.action_id, chunk);
      }
      if (stream_closed) {
        platform_release_process(it->first);
        release_tokens_shutdown.push_back(it->first);
      }
    }
    for (std::size_t j = 0; j < release_tokens_shutdown.size(); ++j) {
      exited_tokens.erase(release_tokens_shutdown[j]);
      running_pids.erase(release_tokens_shutdown[j]);
    }
    if (!running_pids.empty()) {
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
  }

  if (producer != NULL) {
    rd_kafka_flush(producer, 3000);
    rd_kafka_destroy(producer);
  }
  rd_kafka_consumer_close(consumer);
  rd_kafka_destroy(consumer);
  return 0;
}
