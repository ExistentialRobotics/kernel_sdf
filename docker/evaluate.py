"""Score one mapping run with the metric definitions of the paper (appendix IX-B and IX-C).

The repository releases the mapping programs but no scoring code, so this is a stand-in written from the text.

SDF:  the program saves the predicted SDF and its gradient on a regular 5 cm grid over the bounding box of the
      ground truth. Error of |SDF| (the paper compares absolute values) and angle between the gradients of the
      unsigned distances, for all points, near (<= 0.2 m from the surface) and far points.
Mesh: points sampled on both meshes; precision, recall, F1 at 5 cm, accuracy, completion, Chamfer-L1.

Cow and Lady has a point cloud instead of a mesh as ground truth: --box limits points, cloud and mesh to a grid
definition file of the repository (scene or cow only), distances go to the nearest point of the cloud, and 54000
points are sampled.
"""

import argparse
import json
from pathlib import Path

import numpy as np
import open3d as o3d
from scipy.spatial import cKDTree


def load_eigen(path: Path) -> np.ndarray:
    """Read erl_common::SaveEigenMatrixToBinaryFile: size, rows, cols (int64), then float32 by column."""
    size, rows, cols = np.fromfile(path, dtype=np.int64, count=3)
    data = np.fromfile(path, dtype=np.float32, offset=24)
    if data.size != size:
        raise ValueError(f"{path}: {data.size} values, {size} expected")
    return data.reshape(cols, rows)


def read_box(path: Path) -> tuple:
    """Lower and upper corner of an axis-aligned grid definition file (size, rotation, center)."""
    rows = dict(line.split(":", 1) for line in path.read_text().splitlines() if ":" in line)
    size, center = (np.array([float(v) for v in rows[k].strip(" []").split(",")]) for k in ("size", "center"))
    return center - size / 2, center + size / 2


def inside(points: np.ndarray, box: tuple) -> np.ndarray:
    return np.all((points >= box[0]) & (points <= box[1]), axis=1)


def closest_points(gt, points: np.ndarray) -> np.ndarray:
    if isinstance(gt, o3d.geometry.PointCloud):
        cloud = np.asarray(gt.points)
        return cloud[cKDTree(cloud).query(points, workers=3)[1]]
    scene = o3d.t.geometry.RaycastingScene(nthreads=3)
    scene.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(gt))
    return scene.compute_closest_points(o3d.core.Tensor(points.copy()), nthreads=3)["points"].numpy()


def sdf_metrics(run: Path, gt, box) -> dict:
    points = load_eigen(run / "test_grid_points.bin")
    pred = load_eigen(run / "test_grid_sdf.bin").ravel()
    grad = load_eigen(run / "test_grid_gradients.bin").astype(np.float64)

    if box is not None:
        keep = inside(points, box)
        points, pred, grad = points[keep], pred[keep], grad[keep]

    diff = points.astype(np.float64) - closest_points(gt, points)
    dist = np.linalg.norm(diff, axis=1)

    err = np.abs(np.abs(pred) - dist)
    norm = np.linalg.norm(grad, axis=1)
    usable = (dist > 1e-6) & (norm > 1e-6) & np.isfinite(norm)
    cos = np.full(len(dist), np.nan)
    cos[usable] = np.sum(diff[usable] * grad[usable], axis=1) / (dist[usable] * norm[usable])
    cos = np.clip(cos, -1.0, 1.0)
    # The gradient of the SDF is turned into the gradient of |SDF| with the predicted sign.
    angle = np.arccos(cos * np.where(pred < 0, -1.0, 1.0))
    angle_raw = np.arccos(cos)

    near = dist <= 0.2
    out = {"grid_points": int(len(dist)), "finite": float(np.isfinite(pred).mean()), "negative": float((pred < 0).mean())}
    for name, mask in (("all", np.ones_like(near)), ("near", near), ("far", ~near)):
        out[f"sdf_mae_{name}_cm"] = float(100 * err[mask].mean())
        out[f"sdf_median_{name}_cm"] = float(100 * np.median(err[mask]))
        out[f"grad_mae_{name}_rad"] = float(np.nanmean(angle[mask]))
        out[f"grad_mae_{name}_signed_rad"] = float(np.nanmean(angle_raw[mask]))
    out["near_share"] = float(near.mean())
    return out


def mesh_metrics(rec: o3d.geometry.TriangleMesh, gt, num: int, delta: float, box) -> dict:
    o3d.utility.random.seed(0)
    if box is not None:
        rec = rec.crop(o3d.geometry.AxisAlignedBoundingBox(*box))
    p = np.asarray(rec.sample_points_uniformly(num).points)
    if isinstance(gt, o3d.geometry.PointCloud):
        q = np.asarray(gt.points)
        q = q[inside(q, box)] if box is not None else q
        q = q[np.random.default_rng(0).choice(len(q), min(num, len(q)), replace=False)]
    else:
        q = np.asarray(gt.sample_points_uniformly(num).points)
    d_p = cKDTree(q).query(p, workers=3)[0]
    d_q = cKDTree(p).query(q, workers=3)[0]
    precision, recall = 100 * (d_p < delta).mean(), 100 * (d_q < delta).mean()
    return {
        "precision": float(precision),
        "recall": float(recall),
        "f1": float(2 * precision * recall / (precision + recall)),
        "accuracy_cm": float(100 * d_p.mean()),
        "completion_cm": float(100 * d_q.mean()),
        "chamfer_l1_cm": float(50 * (d_p.mean() + d_q.mean())),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("run", type=Path, help="output folder of the mapping program")
    parser.add_argument("gt", type=Path, help="ground truth: triangle mesh, or point cloud with --box")
    parser.add_argument("--box", type=Path, help="grid definition file")
    parser.add_argument("--result", type=Path, help="output file (default <run>/metrics.json)")
    parser.add_argument("--samples", type=int, default=2_000_000)
    parser.add_argument("--delta", type=float, default=0.05)
    args = parser.parse_args()

    box = read_box(args.box) if args.box else None
    path = str(args.gt)
    gt = o3d.io.read_point_cloud(path) if box is not None else o3d.io.read_triangle_mesh(path)
    result = sdf_metrics(args.run, gt, box)
    rec = o3d.io.read_triangle_mesh(str(args.run / "built_mesh.ply"))
    result.update(mesh_metrics(rec, gt, args.samples, args.delta, box))
    out = args.result or args.run / "metrics.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(result, indent=1))
    print(json.dumps(result, indent=1))


if __name__ == "__main__":
    main()
