import reframe as rfm
import reframe.utility.sanity as sn
import os
from pathlib import Path

# Test of MPI I/O
@rfm.simple_test
class LustreMpichBaseMPIIOTest(rfm.RunOnlyRegressionTest):
    """
    The mode variable determines what type of testing being done
        local_image:    Testing an image stored locally on the system
        quay_image:     Testing an image that is stored in quay
    The image_name variable specifies the image being tested
        If this is a local image, it should be the full name of the .sif file WITHOUT the .sif extension,
        and it should be stored under setonix/mpi/artifacts/singularityImages
        If this is an image stored in quay, it should be the full name + tag of the
        image in the quay.io format, i.e. image_name:tag
    """
    # Test parameter
    num_nodes = parameter([1, 2])

    # Metadata
    descr = 'lustre-mpich-base container MPI I/O test'
    maintiners = ['Craig Meyer']

    # Valid systems and PEs
    valid_systems = ['setonix:work', 'joey:work']
    valid_prog_environs = ['PrgEnv-gnu']

    # Modules to load
    modules = ['singularity/4.3.5-mpi']

    # Specify the mode of operation and singularity image to test
    mode = variable(str, value = 'quay_image')
    image_name = variable(str, value = 'mpich-lustre-base:mpich4.2.2-lustrerelease-ubuntu24.04')

    # Point tests to source file
    script_dir = Path(__file__).resolve().parent
    sourcesdir = str((script_dir / 'fixtures').resolve())
    # Point tests to container image to run
    container_dir = str((script_dir / '../artifacts/singularityImages'))

    # Compilation and execution
    num_files = variable(int, value = 10)
    file_size = variable(float, value = 1e8) # in bytes, 100MB
    sourcepath = 'mpi_io.cpp'
    binary = './mpi_io.exe'
    executable = 'singularity'
    executable_opts = f'exec $SINGULARITY_IMAGE {binary} {num_files} {file_size} $(pwd)'.split(' ')

    # Performance reference
    # NOTE: These are conservative numbers since primary purpose of test is functionality
    #       Performance should always fall in these bounds unless there is a sharp decline (30% or more)
    reference = {
        'joey:work': {
            'collective_write_avg': (500, -0.2, None, 'MB/s'),
            'non-collective_write_avg': (1000, -0.2, None, 'MB/s'),
            'collective_read_avg': (500, -0.2, None, 'MB/s'),
            'non-collective_read_avg': (1000, -0.2, None, 'MB/s'),
        },
        'setonix:work': {
            'collective_write_avg': (500, -0.2, None, 'MB/s'),
            'non-collective_write_avg': (1000, -0.2, None, 'MB/s'),
            'collective_read_avg': (500, -0.2, None, 'MB/s'),
            'non-collective_read_avg': (1000, -0.2, None, 'MB/s'),
        }
    }
    
    @run_after('setup')
    def set_test_resources(self):
        self.num_tasks_per_node = 4
        self.num_tasks = self.num_tasks_per_node * self.num_nodes
        self.num_cpus_per_task = 1
        self.time_limit = '10m'
    @run_after('setup')
    def get_image(self):
        # Point test to locally stored container image
        if self.mode == 'local_image':
            self.script_dir = Path(__file__).resolve().parent
            self.container_dir = str((self.script_dir / '../artifacts/singularityImages'))
        # Pull container from quay.io into this test's stage directory
        elif self.mode == 'quay_image':
            quay_path = f"docker://quay.io/pawsey/{self.image_name}"
            self.prerun_cmds += [f'singularity pull --disable-cache {self.image_name + ".sif"} {quay_path}']
            self.container_dir = self.stagedir
        self.image_path = os.path.join(self.container_dir, self.image_name + '.sif')
    @run_after('setup')
    def setup_env(self):
        self.env_vars = {
            'SINGULARITY_IMAGE': self.image_path,
            'MPICH_ENV_DISPLAY': '1',
            'MPICH_MEMORY_REPORT': '1',
            'MPICH_OFI_VERBOSE': '1',
            'OMP_NUM_THREADS': '1',
        }

    @run_before('run')
    def compilation_stage(self):
        self.prerun_cmds += [
            'echo "=== Compilation check ==="',
            f'{self.executable} exec $SINGULARITY_IMAGE '
            f'mpic++ -O2 {self.sourcepath} -o {self.binary} && echo "Compilation successful!"',
            'echo',
        ]
    @run_before('run')
    def linkage_state(self):
        self.prerun_cmds += [
            'echo "=== Linkage check ==="',
            f'{self.executable} exec $SINGULARITY_IMAGE '
            f"ldd {self.binary} | grep -E 'mpi|fabric|cxi|pmi|pmix|pals|xpmem' || true ",
            'echo',
            'echo "=== Runtime check ==="',
        ]

    @sanity_function
    def assert_success(self):
        compilation_condition = sn.all([
            sn.assert_true(os.path.exists(self.binary)),
            sn.assert_found('Compilation successful!', self.stdout),
        ])
        linkage_condition = sn.all([
            sn.assert_found('/opt/cray/pe/mpich', self.stdout),
            sn.assert_found('/opt/cray/libfabric', self.stdout),
        ])
        runtime_condition = sn.all([
            sn.assert_found('MPI_CONTAINER_IO_SUCCESS', self.stdout),
            sn.assert_eq(sn.count(sn.extractall('Completed collective read from', self.stdout)), self.num_files),
            sn.assert_eq(sn.count(sn.extractall('Completed non-collective read from', self.stdout)), self.num_files),
            sn.assert_eq(sn.count(sn.extractall('Completed collective write to', self.stdout)), self.num_files),
            sn.assert_eq(sn.count(sn.extractall('Completed non-collective write to', self.stdout)), self.num_files),
        ])
        return sn.all([
            compilation_condition,
            linkage_condition,
            runtime_condition
        ])

    @run_before('performance')
    def set_perf_vars(self):
        self.perf_variables = {
            'collective_write_avg': self.extract_mpi_bandwidth(),
            'non-collective_write_avg': self.extract_mpi_bandwidth(mode = 'non-collective write'),
            'collective_read_avg': self.extract_mpi_bandwidth(mode = 'collective read'),
            'non-collective_read_avg': self.extract_mpi_bandwidth(mode = 'non-collective read'),
        }
    @performance_function('MB/s')
    def extract_mpi_bandwidth(self, mode = 'collective write', kind = 'average'):
        bw = sn.evaluate(sn.findall(rf'.*\s{mode}.*bandwidth ([0-9]+.[0-9]+) MB\/s', self.stdout))
        nfiles = len(bw)
        return sum([float(x.groups()[0]) for x in bw]) / nfiles