# 3D models and animations

    bikes/      hero e-bike parts            < 25,000 triangles per bike (LOD0)
    traffic/    sedans, SUVs, utes           <  5,000
    police/     pursuit cars, helicopter     <  8,000
    people/     rider, pedestrians
    kits/       unmodified Kenney / Quaternius kits
    _private/   files that may ship in the game but not in the repository (Mixamo)

Every file needs an entry in `scripts/assets/models_manifest.json` (source,
author, licence, attribution). `scripts/assets/fetch_models.py check` verifies
the ledger and the triangle budgets; `blender_lod.py` decimates and adds
LODs. No real brand logos, number plates or police insignia.

## User-supplied models (not in the repository)

    maps/tokyo/   Tokyo street scene kit + collision + layout
    bikes/<id>/   ronny, moto_e
    cars/<id>/    sedan_n, suv_fe, ute_cruz

Built from the owner's own archives by `scripts/models/process_user_models.sh`
and copied here by `scripts/models/install_user_models.sh`; ledger with the
(still unconfirmed) licences in `manifest_user_models.json`, details in
`docs/USER_MODELS.md`. Everything that uses them falls back to placeholders
when they are absent.
