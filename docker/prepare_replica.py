"""Convert Replica sequences in vMAP format to the layout read by erl_geometry::ReplicaRgbd.

vMAP format (input):  <in>/room_0/imap/00/{depth/depth_<i>.png, traj_w_c.txt}, depth in millimetres
                      <in>/room_0/habitat/mesh_semantic.ply (the original Replica mesh)
Output:               <out>/room0_mesh.ply, <out>/room0/traj.txt,
                      <out>/room0/results/{depth<i:06d>.png, frame<i:06d>.jpg}, depth scale 6553.5 per metre
                      <out>/room0_grid.yaml, the query grid: the minimal oriented bounding box of the mesh

The images are 1200x680 with fx = fy = 600, cx = 599.5, cy = 339.5, as the loader expects. The mapping does not
use colour, but the loader opens a colour image for every frame, so all frames link to one grey image.

The files config/replica/grid_def/*.yaml hold the size of this box, but with centre 0 and no rotation, that is in the
frame of the box itself. The box is therefore computed again here in the frame of the original mesh.
"""

import argparse
import shutil
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np
import open3d as o3d
from PIL import Image
from scipy.spatial import ConvexHull
from scipy.spatial.transform import Rotation

SCALE = 6553.5 / 1000.0


def convert_depth(src: Path, dst: Path) -> None:
    depth = np.asarray(Image.open(src)).astype(np.float64)
    if depth.shape != (680, 1200):
        raise ValueError(f"{src}: unexpected size {depth.shape}")
    out = np.rint(depth * SCALE)
    out[out > 65535] = 0  # beyond 10 m the format has no value: mark as missing
    Image.fromarray(out.astype(np.uint16)).save(dst, compress_level=1)


def convert_mesh(src: Path, dst: Path) -> None:
    """Read the binary quad mesh of Replica (Open3D rejects its header) and write a triangle mesh."""
    counts = {}
    with open(src, "rb") as f:
        while (line := f.readline().decode("ascii").strip()) != "end_header":
            if line.startswith("element"):
                counts[line.split()[1]] = int(line.split()[2])
        vertex = np.dtype([("xyz", "<f4", 3), ("normal", "<f4", 3), ("rgb", "u1", 3)])
        face = np.dtype([("n", "u1"), ("v", "<u4", 4), ("object", "<u2")])
        vertices = np.fromfile(f, vertex, counts["vertex"])
        faces = np.fromfile(f, face, counts["face"])
    if len(vertices) != counts["vertex"] or len(faces) != counts["face"] or np.any(faces["n"] != 4):
        raise ValueError(f"{src}: not a complete quad mesh")
    quads = faces["v"].astype(np.int32)
    mesh = o3d.geometry.TriangleMesh(
        o3d.utility.Vector3dVector(vertices["xyz"].astype(np.float64)),
        o3d.utility.Vector3iVector(np.concatenate([quads[:, [0, 1, 2]], quads[:, [0, 2, 3]]])),
    )
    if not o3d.io.write_triangle_mesh(str(dst), mesh):
        raise OSError(f"cannot write {dst}")


def minimal_box(points: np.ndarray) -> tuple:
    """Smallest box with one side on a face of the convex hull and one on an edge: size, axes (columns), centre."""
    hull = ConvexHull(points)
    corners = points[hull.vertices]
    normals = np.unique(np.round(hull.equations[:, :3], 6), axis=0)
    best = None
    for z in normals / np.linalg.norm(normals, axis=1, keepdims=True):
        x = np.cross(z, [1.0, 0.0, 0.0] if abs(z[0]) < 0.9 else [0.0, 1.0, 0.0])
        x /= np.linalg.norm(x)
        flat = corners @ np.stack([x, np.cross(z, x)], axis=1)
        outline = flat[ConvexHull(flat).vertices]
        edges = np.roll(outline, -1, axis=0) - outline
        for angle in np.unique(np.round(np.arctan2(edges[:, 1], edges[:, 0]) % (np.pi / 2), 6)):
            u = np.cos(angle) * x + np.sin(angle) * np.cross(z, x)
            axes = np.stack([u, np.cross(z, u), z], axis=1)
            local = corners @ axes
            size = np.ptp(local, axis=0)
            if best is None or size.prod() < best[0].prod():
                best = (size, axes, axes @ (local.min(axis=0) + size / 2))
    return best


def write_grid(mesh_file: Path, yaml_file: Path) -> None:
    size, axes, center = minimal_box(np.asarray(o3d.io.read_triangle_mesh(str(mesh_file)).vertices))
    x, y, z, w = Rotation.from_matrix(axes).as_quat()
    rotation = [float(v) for v in (w, x, y, z)]
    yaml_file.write_text(f"size: {size.tolist()}\nrotation: {rotation}\ncenter: {center.tolist()}\n")
    print(f"{yaml_file.name}: size {np.round(size, 3)}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("input", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--grid-only", action="store_true", help="write only the query grid of converted scenes")
    parser.add_argument("scenes", nargs="+", help="for example room_0 office_3")
    args = parser.parse_args()

    for scene in args.scenes:
        name = scene.replace("_", "")
        if args.grid_only:
            write_grid(args.output / f"{name}_mesh.ply", args.output / f"{name}_grid.yaml")
            continue
        seq = args.input / scene / "imap" / "00"
        results = args.output / name / "results"
        results.mkdir(parents=True, exist_ok=True)
        convert_mesh(args.input / scene / "habitat" / "mesh_semantic.ply", args.output / f"{name}_mesh.ply")
        shutil.copyfile(seq / "traj_w_c.txt", args.output / name / "traj.txt")
        write_grid(args.output / f"{name}_mesh.ply", args.output / f"{name}_grid.yaml")
        num = len(np.loadtxt(seq / "traj_w_c.txt"))
        grey = results / "grey.jpg"
        Image.new("RGB", (1200, 680), (128, 128, 128)).save(grey)
        for i in range(num):
            link = results / f"frame{i:06d}.jpg"
            if not link.is_symlink():
                link.symlink_to(grey.name)
        with ThreadPoolExecutor(3) as pool:
            jobs = [
                pool.submit(convert_depth, seq / "depth" / f"depth_{i}.png", results / f"depth{i:06d}.png")
                for i in range(num)
            ]
            for job in jobs:
                job.result()
        print(f"{name}: {num} frames")


if __name__ == "__main__":
    main()
