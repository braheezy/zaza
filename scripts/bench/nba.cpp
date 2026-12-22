// NanoBoyAdvance v1.8.3. Arguments: BIOS, cartridge, display frames.
#include <platform/loader/bios.hpp>
#include <platform/loader/rom.hpp>
#include <iostream>

int main(int argc, char** argv) {
    if (argc != 4) return 1;
    auto core = nba::CreateCore(std::make_shared<nba::Config>());
    if (nba::BIOSLoader::Load(core, argv[1]) != nba::BIOSLoader::Result::Success ||
        nba::ROMLoader::Load(core, argv[2], "empty.sav") != nba::ROMLoader::Result::Success) return 2;
    core->Reset();
    const int frames = std::stoi(argv[3]);
    for (int i = 0; i < frames; ++i) core->RunForOneFrame();
    std::cout << "\nok " << frames << '\n';
}
