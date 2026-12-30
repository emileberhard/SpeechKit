ReDimNet2+ B6 speaker model by LAB260, a robustness-oriented adaptation of the ReDimNet2-B6 backbone.

Weights: https://huggingface.co/lab260/redimnet2-plus/tree/8c27e7129ed1f532062e82f507c172ef70a4cfe5, licensed under the Apache License 2.0 (see Apache-2.0.txt).

Changes: converted to Core ML with a fixed two-second input, weights after the spectrogram front end stored at 16-bit precision.

The converted graph follows model code from https://github.com/lab260ai/redimnet2-plus/tree/2a8d6dbd6d85e337a20b1d74ed3323c44bff86c5, which includes ReDimNet code by ID R&D, both under the MIT License:

MIT License

Copyright (c) 2026 LAB260

Copyright (c) 2024 ID R&D, Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
