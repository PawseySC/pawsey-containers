FROM quay.io/pawsey/rocm-mpich-base:rocm6.2.4-mpich3.4.3-ubuntu24.04

# Use bash to support string substitution.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# ROCm environment
ENV ROCM_RELEASE 6.2.4
ENV ROCM_PATH /opt/rocm-$ROCM_RELEASE
ENV PATH $ROCM_PATH/bin:$ROCM_PATH/llvm/bin:$PATH
ENV LD_LIBRARY_PATH $LD_LIBRARY_PATH:$ROCM_PATH/lib:/opt/miniforge3/lib
ENV JAX_PLATFORMS "rocm,cpu"

ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update --quiet \
    && apt-get install --no-install-recommends --yes --quiet \
        build-essential \
        cmake \
        git \
        hmmer \
        kalign \
        tzdata \
        wget \
		clang \
        doxygen \
    && rm -rf /var/lib/apt/lists/* \
    && apt-get autoremove --yes \
    && apt-get clean

WORKDIR /opt

RUN git clone https://github.com/deepmind/alphafold.git /app/alphafold && \
    cd /app/alphafold && \
    git checkout e9b68483fc8764e7a1906e74a5d1f0ea2137311d
COPY stereo_chemical_props.txt /app/alphafold/alphafold/common/

# Install miniforge (mamba)
RUN set -eux ; \
    curl -L -O "https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-$(uname)-$(uname -m).sh" ; \
    bash Miniforge3-$(uname)-$(uname -m).sh -b -p /opt/miniforge3 -s ; \
    rm -rf ./Miniforge3-*
ENV PATH /opt/miniforge3/bin:$PATH

RUN mamba install -y -c conda-forge -c bioconda \
    python=3.11 \
    pdbfixer==1.12 \
    bioconda::hhsuite=3.3.0 && \
    mamba clean -afy
RUN /opt/miniforge3/bin/python -m pip install uv

# Install pip packages.
COPY requirements.txt run_msa.py  run_predict.py /app/alphafold
ENV PIP_NO_CACHE_DIR=true
ENV UV_NO_CACHE=1 \
    UV_LINK_MODE=copy
# Build the ROCm JAX archive as 0.4.34, not a .dev version rejected by Orbax.
RUN uv pip install --python /opt/miniforge3/bin/python -r /app/alphafold/requirements.txt && \
    uv pip uninstall --python /opt/miniforge3/bin/python jax jaxlib  && \
    JAX_RELEASE=1 uv pip install --python /opt/miniforge3/bin/python "https://github.com/ROCm/jax/releases/download/rocm-jax-v0.4.34/jaxlib-0.4.34-cp311-cp311-manylinux_2_28_x86_64.whl" "https://github.com/ROCm/jax/releases/download/rocm-jax-v0.4.34/jax_rocm60_pjrt-0.4.34-py3-none-manylinux_2_28_x86_64.whl" "https://github.com/ROCm/jax/releases/download/rocm-jax-v0.4.34/jax_rocm60_plugin-0.4.34-cp311-cp311-manylinux_2_28_x86_64.whl" "https://github.com/ROCm/jax/archive/refs/tags/rocm-jax-v0.4.34.tar.gz" \
    && uv pip check --python /opt/miniforge3/bin/python

RUN set -eux ; \
    sed -i 's|tolerance = tolerance \* ENERGY|tolerance = tolerance * ENERGY / unit.nanometer|' /app/alphafold/alphafold/relax/amber_minimize.py && \
    sed -i 's#CUDA#HIP#g' /app/alphafold/alphafold/relax/amber_minimize.py

# bfloat16 is disabled in this config: the ROCm 6.2.4 LLVM backend cannot select
# the i1 -> bf16 conversion that the multimer model emits, aborting at compile time.
COPY config.py /app/alphafold/alphafold/model/config.py

WORKDIR /app/alphafold

COPY config.py Dockerfile requirements.txt run_msa.py run_predict.py /opt/docker-recipes/
LABEL org.opencontainers.image.authors="Sarah Beecroft <sarah.beecroft@csiro.au>" \
      org.opencontainers.image.description="AlphaFold v2.3.2 with ROCm 6.2.4 support on Ubuntu 24.04 for AMD GPUs with some helper scripts to make it work with NF-core ProteinFold pipeline" \
      org.opencontainers.image.source="https://github.com/PawseySC/GPU_biology/alphafold2/v2.3.2/rocm6.2.4_proteinfold" \
      org.opencontainers.image.name="alphafold2v2.3.2_rocm6.2.4_proteinfold"

ENV XLA_FLAGS='--xla_gpu_enable_command_buffer= --xla_gpu_autotune_level=0' \
    HIP_VISIBLE_DEVICES="0" \
    ROCR_VISIBLE_DEVICES="0"
