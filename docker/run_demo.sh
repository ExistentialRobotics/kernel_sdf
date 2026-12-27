#!/bin/bash
# Run the mapping program of the repository without a display, with the released configuration, and score the result.
#
# Default (SCENES=hotel): a short check with the packaged Replica hotel mesh and simulated LiDAR scans. It needs no data
# and tells only whether the program works. The other scenes are compared with Tables II and III of the paper.
#
#   SCENES  "hotel" (default), or names such as "room0 office1" (Replica), "cow_lady" (Cow and Lady)
#   FRAMES  last frame, -1 = all (default); STRIDE  use every n-th frame (default 1; hotel: 10)
#   NOISE   axial depth noise of the paper, Replica RGB-D scenes only (default true)
#   FINAL   extra updates without new data after the last frame, --num_final_iterations (default -1 = none, as released)
#   FLUSH   "true": write and read the map before the query grid (--test_io), which first trains all waiting GPs (default false)
#   STRICT  "1": the accuracy limit of the short check (median SDF error <= 5 cm) counts for the exit code too; it is missed
#   DATA    data folder (default /data, layout of prepare_replica.py); OUT  output folder (default /out)
#   RUN_TIMEOUT  seconds allowed for one scene (default 14400)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CFG="$ROOT/src/erl_gp_sdf/config"
BIN="$(find "$ROOT/build" -type f -name test_bayesian_hilbert_gp_sdf_mapping_3d | head -n 1)"
PY="${PY:-/opt/venv/bin/python}"
DATA="${DATA:-/data}"; OUT="${OUT:-/out}"
SCENES="${SCENES:-hotel}"; FRAMES="${FRAMES:--1}"; NOISE="${NOISE:-true}"; FINAL="${FINAL:--1}"; FLUSH="${FLUSH:-false}"

status=0       # 1 if a program ended with an error or the short check failed
runs=()        # finished runs to compare with the paper
for scene in $SCENES; do
    run="$OUT/$scene"
    mkdir -p "$run" && cd "$run" || exit 1  # the program also creates a folder in the current directory
    stride="${STRIDE:-1}"
    if [ "$scene" = hotel ]; then
        stride="${STRIDE:-10}"
        mesh="$run/replica-hotel-0.ply"
        [ -f "$mesh" ] || tar -xzf "$ROOT/src/erl_gp_sdf/data/replica-hotel-0.ply.tar.gz" -C "$run" || exit 1
        args=(--dataset_type mesh --mesh_file "$mesh" --traj_file "$ROOT/src/erl_gp_sdf/data/replica-hotel-0-traj.txt"
            --surf_map_config_file "$CFG/replica/bayesian_hilbert/surf_mapping_lidar_360_float.yaml"
            --sdf_map_config_file "$CFG/replica/bayesian_hilbert/sdf_mapping_lidar_360_float.yaml")
    elif [ "$scene" = cow_lady ]; then
        # Real data: no noise is added. The grid is the box of the whole scene; the cow is a part of it.
        args=(--dataset_type cow_and_lady --cow_and_lady_dir "$DATA/cow_and_lady"
            --surf_map_config_file "$CFG/cow_and_lady/bayesian_hilbert/surf_mapping_float.yaml"
            --sdf_map_config_file "$CFG/cow_and_lady/bayesian_hilbert/sdf_mapping_float.yaml"
            --test_grid_def_yaml_file "$CFG/cow_and_lady/grid-scene.yaml")
    else
        args=(--dataset_type replica_rgbd --replica_rgbd_dir "$DATA" --replica_rgbd_scene_name "$scene"
            --surf_map_config_file "$CFG/replica/bayesian_hilbert/surf_mapping_rgbd_float.yaml"
            --sdf_map_config_file "$CFG/replica/bayesian_hilbert/sdf_mapping_rgbd_float.yaml"
            --add_sensor_noise "$NOISE" --sensor_noise_type axial --sensor_noise_axial_scale 0.0025
            --test_grid_def_yaml_file "$DATA/${scene}_grid.yaml")
    fi
    echo "[demo] $scene: mapping, every $stride. frame; log in $run/run.log"
    # The program always opens a window: Xvfb gives it one. --vis_stride keeps it from redrawing the map, and the
    # follow map is reduced to 40 x 25 = 1000 query points per frame (the QT-1k of Table IV).
    timeout "${RUN_TIMEOUT:-14400}" xvfb-run -a -s "-screen 0 1280x720x24" \
        bash "$ROOT/docker/run_windowed.sh" "$BIN" --gtest_filter=GpSdfMapping.BayesianHilbert3Df \
        "${args[@]}" \
        --end_wp_idx "$FRAMES" --seq_stride "$stride" --num_final_iterations "$FINAL" --test_io "$FLUSH" \
        --test_grid_at_end true --test_res_grid 0.05 \
        --test_follow_map_xs 40 --test_follow_map_ys 25 --vis_stride 1000000 \
        --show_geometries "all,-gt_scene,-pcd_obs,-pcd_surf_points,-line_set_surf_normals,-mesh_surf,-line_set_clusters" \
        --output_dir "$run" --add_datetime_to_output_dir false \
        2>&1 | grep --line-buffered -v "\[DEBUG\]" > "$run/run.log"
    code=${PIPESTATUS[0]}
    if [ $code -ne 0 ]; then
        echo "[demo] $scene: the mapping program ended with code $code; last lines of $run/run.log:"
        tail -n 15 "$run/run.log"
        status=1
        continue
    fi
    if [ "$scene" = hotel ]; then
        "$PY" "$ROOT/docker/evaluate.py" "$run" "$mesh" --samples 200000 > "$run/evaluate.log" 2>&1 &&
        "$PY" "$ROOT/docker/report.py" --check "$run" || { tail -n 5 "$run/evaluate.log"; status=1; }
        continue
    elif [ "$scene" = cow_lady ]; then
        gt="$DATA/cow_and_lady/cow_and_lady_gt.ply"
        "$PY" "$ROOT/docker/evaluate.py" "$run" "$gt" --samples 54000 \
            --box "$CFG/cow_and_lady/grid-scene.yaml" > "$run/evaluate.log" 2>&1 &&
        "$PY" "$ROOT/docker/evaluate.py" "$run" "$gt" --samples 54000 \
            --box "$CFG/cow_and_lady/grid-cow_only.yaml" --result "$OUT/cow/metrics.json" >> "$run/evaluate.log" 2>&1 &&
        cp "$run/run.log" "$OUT/cow/run.log"
    else
        "$PY" "$ROOT/docker/evaluate.py" "$run" "$DATA/${scene}_mesh.ply" > "$run/evaluate.log" 2>&1
    fi || { echo "[demo] $scene: scoring failed"; tail -n 5 "$run/evaluate.log"; status=1; continue; }
    runs+=("$run")
    if [ "$scene" = cow_lady ]; then runs+=("$OUT/cow"); fi
done

if [ $status -ne 0 ]; then echo "[demo] RESULT: FAIL (see the messages above)"; exit 1; fi
if [ ${#runs[@]} -eq 0 ]; then
    echo "[demo] RESULT: PASS (the program works; this short check does not judge the accuracy or compare with the paper)"
    exit 0
fi
echo "[demo] The program works. Comparison with the paper, scoring written by us:"
if "$PY" "$ROOT/docker/report.py" "${runs[@]}"; then echo "[demo] RESULT: PASS (all limits met)"; exit 0; fi
echo "[demo] RESULT: FAIL (the program works, but at least one limit of the comparison is not met)"
echo "[demo]   This does not mean that the image is broken: our own full runs missed limits too. Compare the numbers above with"
echo "[demo]   docker/REPLICATION_LOG.md; with fewer frames (FRAMES, STRIDE) they are worse."
exit 1
