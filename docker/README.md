# Headless demo of Kernel-SDF in Docker

One image (Ubuntu 24.04, CPU only) with the core C++ library, the mapping program of the paper's Replica and
Cow & Lady experiments, and a scoring script. It needs no ROS and no display.

```bash
git submodule update --init
docker build -t kernel_sdf:demo .                     # --build-arg JOBS=8 to use more compile jobs
docker run --rm kernel_sdf:demo                       # short check, no data needed: about 2 minutes
```

The short check maps the packaged Replica hotel mesh with simulated LiDAR scans (every 10th pose of the packaged trajectory).
It ends with `PASS` if the program ends normally, writes a mesh and predicts only finite SDF values. It also prints the median
error of the SDF beside a limit of 5 cm, which we chose before the first run and which is **missed** (7.2 cm). A large
part comes from the LiDAR configuration: `log_lambda` is 40 there (500 for RGB-D), and a small value makes the predicted distances
too short, as the appendix of the paper explains; with 200 we got 4.0 cm. With `-e STRICT=1` this limit counts for the exit code. To keep the output, add
`-v "$PWD/out:/out"`.

## Replica: comparison with Tables II and III

`prepare_replica.py` converts scenes in the vMAP format (`<vmap>/room_0/imap/00/depth/...`,
`<vmap>/room_0/imap/00/traj_w_c.txt`, `<vmap>/room_0/habitat/mesh_semantic.ply`; link in the README of
https://github.com/kxhit/vMAP) to the layout that `erl_geometry::ReplicaRgbd` reads:

```bash
mkdir -p data out && chmod a+rwx data out
docker run --rm -v <vmap>:/in:ro -v "$PWD/data:/data" kernel_sdf:demo \
    /opt/venv/bin/python docker/prepare_replica.py /in /data room_0
docker run --rm -e SCENES=room0 -v "$PWD/data:/data:ro" -v "$PWD/out:/out" kernel_sdf:demo    # all 2000 frames, 45 minutes
docker run --rm -e SCENES="room0 office1" -e STRIDE=5 -v "$PWD/data:/data:ro" -v "$PWD/out:/out" kernel_sdf:demo
```

Other options: `NOISE=false` leaves out the depth noise of the paper. `FINAL=400` lets the program go on for up to 400
updates without new data after the last frame (its option `--num_final_iterations`, off by default). `FLUSH=true` lets it
write and read the map before the query grid (its option `--test_io`); writing first updates all GPs that still wait for data
(needs more memory: `--test_io` holds a second copy of the map). Without it, 20,528 GPs still waited at the end of room0.

One frame takes about one second on three CPU cores. room0 needs about 13 GB of memory, Cow and Lady about 30 GB, more with
`FLUSH=true`. **With the default settings room0 does not meet the limits (F1 72.5, paper 95.86), so this comparison ends with
`FAIL` and exit code 1, also with a healthy image.** `REPLICATION_LOG.md` describes what we know about the difference.

For each scene the demo prints our numbers beside row "Ours" of Tables II and III, and then `[demo] RESULT: PASS` or
`FAIL`: F1 at most 3 points below the paper, and Chamfer-L1, the SDF errors and the mean gradient error at most 20 % above it.

## Cow and Lady

```bash
# data.bag and cow_and_lady_gt.ply: https://doi.org/10.3929/ethz-b-000721636
docker run --rm -v <download>:/in:ro -v "$PWD/data:/data" kernel_sdf:demo \
    /opt/venv/bin/python docker/extract_cow_and_lady.py /in/data.bag /data/cow_and_lady
cp <download>/cow_and_lady_gt.ply data/cow_and_lady/
docker run --rm -e SCENES="cow_lady" -v "$PWD/data:/data:ro" -v "$PWD/out:/out" kernel_sdf:demo
```

## What is ours

- `run_windowed.sh`: moves the pointer on the virtual display, because the program waits for a window event at its end.
- `evaluate.py`: the repository has no scoring code, so this follows the text of the paper (appendix IX-B and IX-C).
- `culled_metrics.py`: not part of the demo; mesh metrics with and without the parts that no camera sees.
- `run_demo.sh`: calls `test_bayesian_hilbert_gp_sdf_mapping_3d` with the released configuration files, under Xvfb.
- Nothing in `src/` is changed.
