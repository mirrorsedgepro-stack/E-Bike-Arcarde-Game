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
