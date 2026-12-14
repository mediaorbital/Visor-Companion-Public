// macOS replacements for the Windows-only functions of usb_bridge.cpp.
// tools/port_bridge.py splices these into usb_bridge_macos.cpp; edit here, not the output.

//@@presence
// One entry per physical device in the IORegistry (macOS has no per-interface aliases).
// Read-only, like the SetupAPI scan it replaces: nothing is opened or claimed.
Json presence(){
    const auto listed=visor::device::mac_usb_parents(0x2ca3,0x0020);
    need(listed.error.empty(),"USB enumeration failed");
    std::set<std::string> parents;std::string serial;
    for(const auto& parent:listed.parents)if(parents.insert(parent.instance).second)serial=parent.serial;
    const int count=static_cast<int>(parents.size());
    return {{"count",count},{"serial",count==1?serial:""}};
}
//@@usb_diagnostics
// IORegistry observation only: no claim and no device command, like the PnP scan on Windows.
// macOS loads no driver for the goggles, so every control function present counts as ready
// and the same driver_status() vocabulary comes out ("interface_missing" when none is listed).
Json usb_diagnostics(){
    const auto attached=presence();
    if(attached.at("count")!=1)return {{"status",attached.at("count")==0?"absent":"multiple"}};
    const int count=visor::device::mac_usb_control_interfaces(0x2ca3,0x0020);
    if(count<0)return {{"status","unknown"}};
    std::vector<visor::companion::DriverObservation> functions(static_cast<size_t>(count),{true,true,0});
    const auto after=presence();
    if(after!=attached)return {{"status","unknown"}};
    return {{"status",visor::companion::driver_status(functions)}};
}
//@@observe
// Same minimal host profile as Windows: protocol capabilities, our own debugger attachment,
// OS and architecture. No process list, driver survey, hardware model or other system data.
bool debugger_present(){
    kinfo_proc info{};size_t size=sizeof(info);int name[]={CTL_KERN,KERN_PROC,KERN_PROC_PID,getpid()};
    return sysctl(name,4,&info,&size,nullptr,0)==0&&(info.kp_proc.p_flag&P_TRACED)!=0;
}
Json observe(){
#if defined(__aarch64__)
    constexpr const char* arch="arm64";
#else
    constexpr const char* arch="x86_64";
#endif
    Json result{{"usb_diagnostics_protocol",1},{"stock_bootstrap_protocol",1},{"stock_identity_protocol",1},{"processes",Json::array()},{"drivers",Json::array()},
        {"notes",Json::array({"System-wide process, driver-service and BIOS surveys are intentionally not collected."})},
        {"host_observation_profile","minimal-v1"},{"debugger_present",debugger_present()},
        {"os","macos"},{"arch",arch}};
    return result;
}
// Same role as the Windows temp-file call: a new, empty, uniquely named file in the user's temp folder.
std::filesystem::path staging_file(){
    std::error_code error;const auto directory=std::filesystem::temp_directory_path(error);
    need(!error,"could not create stock staging file");
    const auto pattern=(directory/"vsrXXXXXX").string();
    std::vector<char> name(pattern.begin(),pattern.end());name.push_back('\0');
    const int descriptor=mkstemp(name.data());need(descriptor>=0,"could not create stock staging file");
    close(descriptor);return std::filesystem::path(name.data());
}
