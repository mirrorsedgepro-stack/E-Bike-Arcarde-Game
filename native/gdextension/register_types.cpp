#include "register_types.h"

#include "ebike_body_3d.h"
#include "ebike_registry.h"

#include <gdextension_interface.h>
#include <godot_cpp/core/defs.hpp>
#include <godot_cpp/godot.hpp>

#include <vector>

using namespace godot;

namespace ebike_gd {

// Function-local static: safe to use from other translation units' static
// initialisers regardless of link order.
static std::vector<RegisterFn> &registrars() {
    static std::vector<RegisterFn> list;
    return list;
}

Registrar::Registrar(RegisterFn fn) { registrars().push_back(fn); }

void run_registrars() {
    for (RegisterFn fn : registrars()) {
        fn();
    }
}

}  // namespace ebike_gd

void initialize_ebike_module(ModuleInitializationLevel p_level) {
    if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
        return;
    }
    GDREGISTER_CLASS(EBikeBody3D);
    ebike_gd::run_registrars();
}

void uninitialize_ebike_module(ModuleInitializationLevel p_level) {
    if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
        return;
    }
}

extern "C" {
GDExtensionBool GDE_EXPORT ebike_library_init(GDExtensionInterfaceGetProcAddress p_get_proc_address,
        const GDExtensionClassLibraryPtr p_library, GDExtensionInitialization *r_initialization) {
    GDExtensionBinding::InitObject init_obj(p_get_proc_address, p_library, r_initialization);
    init_obj.register_initializer(initialize_ebike_module);
    init_obj.register_terminator(uninitialize_ebike_module);
    init_obj.set_minimum_library_initialization_level(MODULE_INITIALIZATION_LEVEL_SCENE);
    return init_obj.init();
}
}
