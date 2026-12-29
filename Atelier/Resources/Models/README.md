# Face Embedding Models

## AdaFace_IR18.mlpackage

- Source: https://github.com/john-rocky/CoreML-Models/releases/tag/adaface-v1
- License: MIT, inherited from the upstream CoreML-Models repository.
- Purpose: offline face-recognition embeddings for Atelier.
- Input: `face_image`, 112x112 face crop.
- Output: `embedding`, 512-dimensional vector.

Atelier stores the output as normalized `Float32` data and compares faces with cosine distance.
