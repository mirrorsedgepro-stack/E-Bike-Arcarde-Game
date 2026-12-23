// Self-registration hook for classes living in native/gdextension/**.
//
// Any .cpp dropped under native/gdextension is compiled into libebike.so
// (CMake globs the directory). To expose a class to Godot without editing
// register_types.cpp, put this at namespace scope in the class's .cpp:
//
//     EBIKE_REGISTER_CLASS(MyNode)            // GDREGISTER_CLASS at scene level
//     EBIKE_REGISTER_ABSTRACT_CLASS(MyBase)   // GDREGISTER_ABSTRACT_CLASS
//
// Base classes must be registered before derived ones; within one .cpp the
// macros run top to bottom, and classes deriving from EBikeBody3D are safe
// because register_types.cpp registers the built-in classes first.
#pragma once
#include <godot_cpp/core/class_db.hpp>

namespace ebike_gd {

using RegisterFn = void (*)();

struct Registrar {
    explicit Registrar(RegisterFn fn);
};

// Called once by register_types.cpp at MODULE_INITIALIZATION_LEVEL_SCENE.
void run_registrars();

}  // namespace ebike_gd

#define EBIKE_REGISTER_CONCAT_(a, b) a##b
#define EBIKE_REGISTER_CONCAT(a, b) EBIKE_REGISTER_CONCAT_(a, b)
#define EBIKE_REGISTER_CLASS(m_class) \
    static ::ebike_gd::Registrar EBIKE_REGISTER_CONCAT(ebike_registrar_, __LINE__)( \
            [] { GDREGISTER_CLASS(m_class); });
#define EBIKE_REGISTER_ABSTRACT_CLASS(m_class) \
    static ::ebike_gd::Registrar EBIKE_REGISTER_CONCAT(ebike_registrar_, __LINE__)( \
            [] { GDREGISTER_ABSTRACT_CLASS(m_class); });
