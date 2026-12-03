// SPDX-License-Identifier: GPL-2.0
/*
 * Opt-in read-only Normal Non-Cacheable mapping of NDS4MiSTer packet slots.
 * Only the FPGA writes these four committed slots. HPS validates the headers,
 * copies records under DMB SY barriers, then acknowledges through the separate
 * Device-mapped control header. The helper replaces its owned Device slot VMA
 * with this mapping; never create a concurrent Device/Normal attribute alias.
 * Control/policy/readback/publication memory is excluded from this aperture.
 */

#include <linux/fs.h>
#include <linux/io.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/version.h>

#define NDS_MEM_INPUT_NC_NAME "nds_mem_input_nc"
#define NDS_INPUT_PHYS_BASE 0x3fc10000UL
#define NDS_INPUT_PHYS_SIZE 0x00040000UL

static int nds_mem_input_nc_mmap(struct file *file, struct vm_area_struct *vma)
{
	const size_t size = vma->vm_end - vma->vm_start;
	const phys_addr_t offset = (phys_addr_t)vma->vm_pgoff << PAGE_SHIFT;
	const phys_addr_t limit =
		(phys_addr_t)NDS_INPUT_PHYS_BASE +
		NDS_INPUT_PHYS_SIZE;

	if (!(vma->vm_flags & VM_READ) ||
	    (vma->vm_flags & (VM_WRITE | VM_EXEC)) ||
	    !size || offset + size < offset ||
	    offset < NDS_INPUT_PHYS_BASE || offset + size > limit)
		return -EPERM;

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 3, 0)
	vm_flags_clear(vma, VM_MAYWRITE | VM_MAYEXEC);
	vm_flags_set(vma, VM_IO | VM_DONTEXPAND | VM_DONTDUMP);
#else
	vma->vm_flags &= ~(VM_MAYWRITE | VM_MAYEXEC);
	vma->vm_flags |= VM_IO | VM_DONTEXPAND | VM_DONTDUMP;
#endif
	vma->vm_page_prot = pgprot_writecombine(vma->vm_page_prot);
	if (remap_pfn_range(vma, vma->vm_start, vma->vm_pgoff,
			    size, vma->vm_page_prot))
		return -EAGAIN;

	return 0;
}

static const struct file_operations nds_mem_input_nc_fops = {
	.owner = THIS_MODULE,
	.mmap = nds_mem_input_nc_mmap,
	.llseek = noop_llseek,
};

static struct miscdevice nds_mem_input_nc_device = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = NDS_MEM_INPUT_NC_NAME,
	.fops = &nds_mem_input_nc_fops,
	.mode = 0400,
};

static int __init nds_mem_input_nc_init(void)
{
	int result = misc_register(&nds_mem_input_nc_device);

	if (result)
		return result;
	pr_info("nds_mem_input_nc: restricted window [0x%lx, 0x%lx)\n",
		NDS_INPUT_PHYS_BASE,
		NDS_INPUT_PHYS_BASE + NDS_INPUT_PHYS_SIZE);
	return 0;
}

static void __exit nds_mem_input_nc_exit(void)
{
	misc_deregister(&nds_mem_input_nc_device);
}

module_init(nds_mem_input_nc_init);
module_exit(nds_mem_input_nc_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("NDS4MiSTer contributors");
MODULE_DESCRIPTION("Read-only Normal-NC NDS4MiSTer input packet slots");
