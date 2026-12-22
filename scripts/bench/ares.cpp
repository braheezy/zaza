// ares v148. Arguments: BIOS, cartridge, display frames.
#include <gba/gba.hpp>
#include <fstream>
#include <iostream>

struct Host : ares::Platform {
    std::shared_ptr<nall::vfs::directory> files = std::make_shared<nall::vfs::directory>();
    auto pak(ares::Node::Object) -> std::shared_ptr<nall::vfs::directory> override { return files; }
};

std::vector<uint8_t> readFile(const char* path) {
    std::ifstream file(path, std::ios::binary | std::ios::ate);
    file.exceptions(std::ios::failbit | std::ios::badbit);
    std::vector<uint8_t> bytes(file.tellg());
    file.seekg(0);
    file.read(reinterpret_cast<char*>(bytes.data()), bytes.size());
    return bytes;
}

int main(int argc, char** argv) {
    if (argc != 4) return 1;
    Host host;
    ares::platform = &host;
    const auto bios = readFile(argv[1]);
    const auto rom = readFile(argv[2]);
    if (bios.size() != 16384 || rom.size() < 192) return 2;
    host.files->append("bios.rom", bios);
    host.files->append("program.rom", rom);
    // Match mia's cartridge hardware for the benchmark games.
    std::string_view data(reinterpret_cast<const char*>(rom.data()), rom.size());
    auto has = [&](auto tag) { return data.find(tag) != data.npos; };
    if (has("FLASH1M_V") || has("FLASH_V") || has("FLASH512_V")) {
        host.files->append("save.flash", std::vector<uint8_t>(has("FLASH1M_V") ? 131072 : 65536, 255));
        host.files->read("save.flash")->setAttribute("manufacturer", "Macronix");
    } else if (has("EEPROM_V")) {
        host.files->append("save.eeprom", 0);
    } else if (has("SRAM_V") || has("SRAM_F_V")) {
        host.files->append("save.ram", std::vector<uint8_t>(32768, 255));
    }
    if (has("SIIRTC_V")) host.files->append("time.rtc", 18);
    ares::Node::System root;
    if (!ares::GameBoyAdvance::load(root, "[Nintendo] Game Boy Advance")) return 3;
    auto port = root->find<ares::Node::Port>("Cartridge Slot");
    port->allocate();
    port->connect();
    root->power();
    root->run(); // ares signals its first boundary at scanline zero, before drawing.
    const int frames = std::stoi(argv[3]);
    for (int i = 0; i < frames; ++i) root->run();
    root->unload();
    std::cout << "ok " << frames << '\n';
}
