// SPDX-License-Identifier: GPL-2.0
/*
 * SmartSens SC035HGS 640x480@120fps Global-Shutter Scan Sensor Driver for Youdao P5
 *
 * Adapted for Linux 6.1 OpenPenOS from Stock P5 4.19 parameters and sc031gs_x3s.c:
 *  - Implements .get_mbus_config pad_op (1-lane MIPI-CSI2 DPHY, MEDIA_BUS_FMT_Y10_1X10)
 *  - Uses exact Stock P5 120fps global-shutter mode (hts=0x0554, vts=0x0210, exp=0x004a)
 *  - Restores post-stream-start 10ms OTP/DPC load sequence ({0x4418, 0x08}, {0x4419, 0x80})
 */

#include <linux/clk.h>
#include <linux/delay.h>
#include <linux/device.h>
#include <linux/gpio/consumer.h>
#include <linux/i2c.h>
#include <linux/module.h>
#include <linux/pm_runtime.h>
#include <linux/regulator/consumer.h>
#include <linux/rk-camera-module.h>
#include <linux/slab.h>
#include <linux/version.h>
#include <media/media-entity.h>
#include <media/v4l2-async.h>
#include <media/v4l2-ctrls.h>
#include <media/v4l2-subdev.h>

#define DRIVER_VERSION			KERNEL_VERSION(0, 0x02, 0x00)

#define SC035HGS_PIXEL_RATE		(85 * 1000 * 1000)
#define SC035HGS_XVCLK_FREQ		24000000
#define SC035HGS_LINK_FREQ_425MHZ	(425 * 1000 * 1000)

#define CHIP_ID				0x00310b
#define SC035HGS_REG_CHIP_ID		0x3107

#define SC035HGS_REG_CTRL_MODE		0x0100
#define SC035HGS_MODE_SW_STANDBY	0x00
#define SC035HGS_MODE_STREAMING		BIT(0)

#define SC035HGS_REG_EXPOSURE		0x3e01
#define SC035HGS_EXPOSURE_MIN		6
#define SC035HGS_EXPOSURE_STEP		1
#define SC035HGS_VTS_MAX		0xffff

#define SC035HGS_REG_COARSE_DGAIN	0x3e06
#define SC035HGS_REG_FINE_DGAIN		0x3e07
#define SC035HGS_REG_COARSE_AGAIN	0x3e08
#define SC035HGS_REG_FINE_AGAIN		0x3e09
#define ANALOG_GAIN_MIN			0x10
#define ANALOG_GAIN_MAX			0x7c0
#define ANALOG_GAIN_STEP		1
#define ANALOG_GAIN_DEFAULT		0x20

#define SC035HGS_REG_FLIP_MIRROR	0x3221
#define SC035HGS_MIRROR_MASK		(0x03 << 1)
#define SC035HGS_FLIP_MASK		(0x03 << 5)

#define SC035HGS_REG_TEST_PATTERN	0x4501
#define SC035HGS_TEST_PATTERN_ENABLE	0xcc
#define SC035HGS_TEST_PATTERN_DISABLE	0xc4

#define SC035HGS_REG_VTS		0x320e
#define REG_NULL			0xffff

#define SC035HGS_REG_VALUE_08BIT	1
#define SC035HGS_REG_VALUE_16BIT	2
#define SC035HGS_REG_VALUE_24BIT	3

#define PIX_FORMAT			MEDIA_BUS_FMT_Y10_1X10
#define SC035HGS_LANES			1
#define SC035HGS_SUBDEV_NAME		"sc035hgs"
#define SC035HGS_DRV_NAME		"sc035hgs_p5"

static const char * const sc035hgs_supply_names[] = {
	"avdd",
	"dovdd",
	"dvdd",
};

#define SC035HGS_NUM_SUPPLIES ARRAY_SIZE(sc035hgs_supply_names)

struct regval {
	u16 addr;
	u8 val;
};

struct sc035hgs_mode {
	u32 width;
	u32 height;
	struct v4l2_fract max_fps;
	u32 hts_def;
	u32 vts_def;
	u32 exp_def;
	const struct regval *reg_list;
};

struct sc035hgs {
	struct i2c_client	*client;
	struct clk		*xvclk;
	struct gpio_desc	*reset_gpio;
	struct gpio_desc	*pwdn_gpio;
	struct regulator_bulk_data supplies[SC035HGS_NUM_SUPPLIES];
	struct v4l2_subdev	subdev;
	struct media_pad	pad;
	struct v4l2_ctrl_handler ctrl_handler;
	struct v4l2_ctrl	*exposure;
	struct v4l2_ctrl	*anal_gain;
	struct v4l2_ctrl	*digi_gain;
	struct v4l2_ctrl	*hblank;
	struct v4l2_ctrl	*vblank;
	struct v4l2_ctrl	*hflip;
	struct v4l2_ctrl	*vflip;
	struct v4l2_ctrl	*test_pattern;
	struct mutex		mutex;
	struct v4l2_fract	cur_fps;
	u32			cur_vts;
	bool			streaming;
	bool			power_on;
	const struct sc035hgs_mode *cur_mode;
	u32			module_index;
	const char		*module_facing;
	const char		*module_name;
	const char		*len_name;
};

#define to_sc035hgs(sd) container_of(sd, struct sc035hgs, subdev)

/* Stock P5 640x480 @ 120fps 1-lane MIPI RAW10 register table */
static const struct regval sc035hgs_p5_120fps_regs[] = {
	{0x0100, 0x00},
	{0x36e9, 0x80},
	{0x36f9, 0x80},
	{0x3000, 0x00},
	{0x3001, 0x00},
	{0x300f, 0x0f},
	{0x3018, 0x13},
	{0x3019, 0xfc},
	{0x301c, 0x78},
	{0x301f, 0x8b},
	{0x3031, 0x0a},
	{0x3037, 0x20},
	{0x303f, 0x01},
	{0x320c, 0x05},
	{0x320d, 0x54},
	{0x320e, 0x02},
	{0x320f, 0x10},
	{0x3217, 0x00},
	{0x3218, 0x00},
	{0x3220, 0x10},
	{0x3223, 0x48},
	{0x3226, 0x74},
	{0x3227, 0x07},
	{0x323b, 0x00},
	{0x3250, 0xf0},
	{0x3251, 0x02},
	{0x3252, 0x02},
	{0x3253, 0x08},
	{0x3254, 0x02},
	{0x3255, 0x07},
	{0x3304, 0x48},
	{0x3305, 0x00},
	{0x3306, 0x98},
	{0x3309, 0x50},
	{0x330a, 0x01},
	{0x330b, 0x18},
	{0x330c, 0x18},
	{0x330f, 0x40},
	{0x3310, 0x10},
	{0x3314, 0x1e},
	{0x3315, 0x30},
	{0x3316, 0x48},
	{0x3317, 0x1b},
	{0x3329, 0x3c},
	{0x332d, 0x3c},
	{0x332f, 0x40},
	{0x3335, 0x44},
	{0x3344, 0x44},
	{0x335b, 0x80},
	{0x335f, 0x80},
	{0x3366, 0x06},
	{0x3385, 0x31},
	{0x3387, 0x39},
	{0x3389, 0x01},
	{0x33b1, 0x03},
	{0x33b2, 0x06},
	{0x33bd, 0xe0},
	{0x33bf, 0x10},
	{0x3621, 0xa4},
	{0x3622, 0x05},
	{0x3624, 0x47},
	{0x3630, 0x4a},
	{0x3631, 0x68},
	{0x3633, 0x52},
	{0x3635, 0x03},
	{0x3636, 0x25},
	{0x3637, 0x8a},
	{0x3638, 0x0f},
	{0x3639, 0x08},
	{0x363a, 0x00},
	{0x363b, 0x48},
	{0x363c, 0x86},
	{0x363e, 0xf8},
	{0x3640, 0x00},
	{0x3641, 0x01},
	{0x36ea, 0x2f},
	{0x36eb, 0x0e},
	{0x36ec, 0x0e},
	{0x36ed, 0x20},
	{0x36fa, 0x2f},
	{0x36fb, 0x10},
	{0x36fc, 0x02},
	{0x36fd, 0x00},
	{0x3908, 0x91},
	{0x391b, 0x81},
	{0x3d08, 0x01},
	{0x3e01, 0x04},
	{0x3e02, 0xa0},
	{0x3e03, 0x2b},
	{0x3e06, 0x0c},
	{0x3f04, 0x03},
	{0x3f05, 0x80},
	{0x4500, 0x59},
	{0x4501, 0xc4},
	{0x4603, 0x00},
	{0x4800, 0x64},
	{0x4809, 0x01},
	{0x4810, 0x00},
	{0x4811, 0x01},
	{0x4837, 0x18},
	{0x5011, 0x00},
	{0x5988, 0x02},
	{0x598e, 0x05},
	{0x598f, 0x17},
	{0x36e9, 0x62},
	{0x36f9, 0x62},
	{REG_NULL, 0x00},
};

static const struct sc035hgs_mode supported_modes[] = {
	{
		.width = 640,
		.height = 480,
		.max_fps = {
			.numerator = 10000,
			.denominator = 1200000,
		},
		.hts_def = 0x0554,
		.vts_def = 0x0210,
		.exp_def = 0x004a,
		.reg_list = sc035hgs_p5_120fps_regs,
	},
};

static const char * const sc035hgs_test_pattern_menu[] = {
	"Disabled",
	"Vertical Color Bar Type 1",
	"Vertical Color Bar Type 2",
	"Vertical Color Bar Type 3",
	"Vertical Color Bar Type 4",
};

static const s64 link_freq_menu_items[] = {
	SC035HGS_LINK_FREQ_425MHZ,
};

static int sc035hgs_write_reg(struct i2c_client *client, u16 reg, u32 len, u32 val)
{
	u32 buf_i, val_i;
	u8 buf[6];
	u8 *val_p;
	__be32 val_be;
	int ret;

	if (len > 4)
		return -EINVAL;

	buf[0] = reg >> 8;
	buf[1] = reg & 0xff;

	val_be = cpu_to_be32(val);
	val_p = (u8 *)&val_be;
	buf_i = 2;
	val_i = 4 - len;

	while (val_i < 4)
		buf[buf_i++] = val_p[val_i++];

	ret = i2c_master_send(client, buf, len + 2);
	if (ret != len + 2)
		return -EIO;

	return 0;
}

static int sc035hgs_write_array(struct i2c_client *client, const struct regval *regs)
{
	u32 i;
	int ret = 0;

	for (i = 0; ret == 0 && regs[i].addr != REG_NULL; i++) {
		ret = sc035hgs_write_reg(client, regs[i].addr,
					 SC035HGS_REG_VALUE_08BIT, regs[i].val);
	}

	return ret;
}

static int sc035hgs_read_reg(struct i2c_client *client, u16 reg, unsigned int len, u32 *val)
{
	struct i2c_msg msgs[2];
	u8 *data_be_p;
	__be32 data_be = 0;
	__be16 reg_addr_be = cpu_to_be16(reg);
	int ret;

	if (len > 4 || !len)
		return -EINVAL;

	data_be_p = (u8 *)&data_be;
	msgs[0].addr = client->addr;
	msgs[0].flags = 0;
	msgs[0].len = 2;
	msgs[0].buf = (u8 *)&reg_addr_be;

	msgs[1].addr = client->addr;
	msgs[1].flags = I2C_M_RD;
	msgs[1].len = len;
	msgs[1].buf = &data_be_p[4 - len];

	ret = i2c_transfer(client->adapter, msgs, ARRAY_SIZE(msgs));
	if (ret != ARRAY_SIZE(msgs))
		return -EIO;

	*val = be32_to_cpu(data_be);
	return 0;
}

static int sc035hgs_get_reso_dist(const struct sc035hgs_mode *mode,
				  struct v4l2_mbus_framefmt *framefmt)
{
	return abs(mode->width - framefmt->width) +
	       abs(mode->height - framefmt->height);
}

static const struct sc035hgs_mode *sc035hgs_find_best_fit(struct v4l2_subdev_format *fmt)
{
	struct v4l2_mbus_framefmt *framefmt = &fmt->format;
	int dist;
	int cur_best_fit = 0;
	int cur_best_fit_dist = -1;
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(supported_modes); i++) {
		dist = sc035hgs_get_reso_dist(&supported_modes[i], framefmt);
		if (cur_best_fit_dist == -1 || dist < cur_best_fit_dist) {
			cur_best_fit_dist = dist;
			cur_best_fit = i;
		}
	}

	return &supported_modes[cur_best_fit];
}

static int sc035hgs_set_fmt(struct v4l2_subdev *sd,
			    struct v4l2_subdev_state *sd_state,
			    struct v4l2_subdev_format *fmt)
{
	struct sc035hgs *sc035hgs = to_sc035hgs(sd);
	const struct sc035hgs_mode *mode;
	s64 h_blank, vblank_def;

	mutex_lock(&sc035hgs->mutex);

	mode = sc035hgs_find_best_fit(fmt);
	fmt->format.code = PIX_FORMAT;
	fmt->format.width = mode->width;
	fmt->format.height = mode->height;
	fmt->format.field = V4L2_FIELD_NONE;

	if (fmt->which == V4L2_SUBDEV_FORMAT_TRY) {
		*v4l2_subdev_get_try_format(sd, sd_state, fmt->pad) = fmt->format;
	} else {
		sc035hgs->cur_mode = mode;
		h_blank = mode->hts_def - mode->width;
		__v4l2_ctrl_modify_range(sc035hgs->hblank, h_blank, h_blank, 1, h_blank);
		vblank_def = mode->vts_def - mode->height;
		__v4l2_ctrl_modify_range(sc035hgs->vblank, vblank_def,
					 SC035HGS_VTS_MAX - mode->height, 1, vblank_def);
		sc035hgs->cur_fps = mode->max_fps;
		sc035hgs->cur_vts = mode->vts_def;
	}

	mutex_unlock(&sc035hgs->mutex);
	return 0;
}

static int sc035hgs_get_fmt(struct v4l2_subdev *sd,
			    struct v4l2_subdev_state *sd_state,
			    struct v4l2_subdev_format *fmt)
{
	struct sc035hgs *sc035hgs = to_sc035hgs(sd);
	const struct sc035hgs_mode *mode = sc035hgs->cur_mode;

	mutex_lock(&sc035hgs->mutex);
	if (fmt->which == V4L2_SUBDEV_FORMAT_TRY) {
		fmt->format = *v4l2_subdev_get_try_format(sd, sd_state, fmt->pad);
	} else {
		fmt->format.width = mode->width;
		fmt->format.height = mode->height;
		fmt->format.code = PIX_FORMAT;
		fmt->format.field = V4L2_FIELD_NONE;
	}
	mutex_unlock(&sc035hgs->mutex);
	return 0;
}

static int sc035hgs_enum_mbus_code(struct v4l2_subdev *sd,
				   struct v4l2_subdev_state *sd_state,
				   struct v4l2_subdev_mbus_code_enum *code)
{
	if (code->index != 0)
		return -EINVAL;
	code->code = PIX_FORMAT;
	return 0;
}

static int sc035hgs_enum_frame_sizes(struct v4l2_subdev *sd,
				     struct v4l2_subdev_state *sd_state,
				     struct v4l2_subdev_frame_size_enum *fse)
{
	if (fse->index >= ARRAY_SIZE(supported_modes))
		return -EINVAL;
	if (fse->code != PIX_FORMAT)
		return -EINVAL;

	fse->min_width  = supported_modes[fse->index].width;
	fse->max_width  = supported_modes[fse->index].width;
	fse->max_height = supported_modes[fse->index].height;
	fse->min_height = supported_modes[fse->index].height;
	return 0;
}

static int sc035hgs_enable_test_pattern(struct sc035hgs *sc035hgs, u32 pattern)
{
	u32 val = pattern ? ((pattern - 1) | SC035HGS_TEST_PATTERN_ENABLE)
			  : SC035HGS_TEST_PATTERN_DISABLE;

	return sc035hgs_write_reg(sc035hgs->client, SC035HGS_REG_TEST_PATTERN,
				  SC035HGS_REG_VALUE_08BIT, val);
}

static void sc035hgs_get_module_inf(struct sc035hgs *sc035hgs, struct rkmodule_inf *inf)
{
	memset(inf, 0, sizeof(*inf));
	strscpy(inf->base.sensor, SC035HGS_SUBDEV_NAME, sizeof(inf->base.sensor));
	strscpy(inf->base.module, sc035hgs->module_name, sizeof(inf->base.module));
	strscpy(inf->base.lens, sc035hgs->len_name, sizeof(inf->base.lens));
}

static long sc035hgs_ioctl(struct v4l2_subdev *sd, unsigned int cmd, void *arg)
{
	struct sc035hgs *sc035hgs = to_sc035hgs(sd);
	long ret = 0;
	u32 stream = 0;

	switch (cmd) {
	case RKMODULE_GET_MODULE_INFO:
		sc035hgs_get_module_inf(sc035hgs, (struct rkmodule_inf *)arg);
		break;
	case RKMODULE_SET_QUICK_STREAM:
		stream = *((u32 *)arg);
		ret = sc035hgs_write_reg(sc035hgs->client, SC035HGS_REG_CTRL_MODE,
					 SC035HGS_REG_VALUE_08BIT,
					 stream ? SC035HGS_MODE_STREAMING : SC035HGS_MODE_SW_STANDBY);
		break;
	default:
		ret = -ENOIOCTLCMD;
		break;
	}

	return ret;
}

static int sc035hgs_set_ctrl_gain(struct sc035hgs *sc035hgs, u32 a_gain)
{
	int ret = 0;
	u32 coarse_again, fine_again, fine_again_reg, coarse_again_reg;
	u32 coarse_dgain_reg, fine_dgain_reg;

	if (a_gain < 0x20) {
		fine_again = a_gain - 16;
		coarse_again = 0x03;
		fine_again_reg = 0x10 | (fine_again & 0x0f);
		coarse_again_reg = coarse_again & 0x1f;
		coarse_dgain_reg = 0x0c;
		fine_dgain_reg = 0x80;
	} else if (a_gain < 0x40) {
		fine_again = (a_gain >> 1) - 16;
		coarse_again = 0x07;
		fine_again_reg = 0x10 | (fine_again & 0x0f);
		coarse_again_reg = coarse_again & 0x1f;
		coarse_dgain_reg = 0x0c;
		fine_dgain_reg = 0x80;
	} else if (a_gain < 0x80) {
		fine_again = (a_gain >> 2) - 16;
		coarse_again = 0x0f;
		fine_again_reg = 0x10 | (fine_again & 0x0f);
		coarse_again_reg = coarse_again & 0x1f;
		coarse_dgain_reg = 0x0c;
		fine_dgain_reg = 0x80;
	} else if (a_gain < 0x100) {
		fine_again = (a_gain >> 3) - 16;
		coarse_again = 0x1f;
		fine_again_reg = 0x10 | (fine_again & 0x0f);
		coarse_again_reg = coarse_again & 0x1f;
		coarse_dgain_reg = 0x0c;
		fine_dgain_reg = 0x80;
	} else if (a_gain < 0x200) {
		fine_again_reg = 0x1f;
		coarse_again_reg = 0x1f;
		coarse_dgain_reg = 0x0c;
		fine_dgain_reg = (a_gain * 0x80 / 0x100) & 0xf8;
	} else if (a_gain < 0x400) {
		fine_again_reg = 0x1f;
		coarse_again_reg = 0x1f;
		coarse_dgain_reg = 0x0d;
		fine_dgain_reg = (a_gain * 0x80 / 0x200) & 0xf8;
	} else {
		fine_again_reg = 0x1f;
		coarse_again_reg = 0x1f;
		coarse_dgain_reg = 0x0f;
		fine_dgain_reg = (a_gain * 0x80 / 0x400) & 0xf8;
	}

	if (a_gain < 0x20) {
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3314, SC035HGS_REG_VALUE_08BIT, 0x1e);
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3317, SC035HGS_REG_VALUE_08BIT, 0x1b);
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3631, SC035HGS_REG_VALUE_08BIT, 0x58);
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3630, SC035HGS_REG_VALUE_08BIT, 0x4a);
	} else if (a_gain < 0x40) {
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3314, SC035HGS_REG_VALUE_08BIT, 0x6f);
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3317, SC035HGS_REG_VALUE_08BIT, 0x10);
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3631, SC035HGS_REG_VALUE_08BIT, 0x48);
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3630, SC035HGS_REG_VALUE_08BIT, 0x4c);
	} else {
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3314, SC035HGS_REG_VALUE_08BIT, 0x76);
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3317, SC035HGS_REG_VALUE_08BIT, 0x15);
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3631, SC035HGS_REG_VALUE_08BIT, 0x48);
		ret |= sc035hgs_write_reg(sc035hgs->client, 0x3630, SC035HGS_REG_VALUE_08BIT, 0x4c);
	}

	ret |= sc035hgs_write_reg(sc035hgs->client, SC035HGS_REG_COARSE_AGAIN,
				  SC035HGS_REG_VALUE_08BIT, coarse_again_reg);
	ret |= sc035hgs_write_reg(sc035hgs->client, SC035HGS_REG_FINE_AGAIN,
				  SC035HGS_REG_VALUE_08BIT, fine_again_reg);
	ret |= sc035hgs_write_reg(sc035hgs->client, SC035HGS_REG_COARSE_DGAIN,
				  SC035HGS_REG_VALUE_08BIT, coarse_dgain_reg);
	ret |= sc035hgs_write_reg(sc035hgs->client, SC035HGS_REG_FINE_DGAIN,
				  SC035HGS_REG_VALUE_08BIT, fine_dgain_reg);

	return ret;
}

static int sc035hgs_set_flip_mirror(struct sc035hgs *sc035hgs, bool is_vflip, bool enable)
{
	u32 val = 0;
	u32 mask = is_vflip ? SC035HGS_FLIP_MASK : SC035HGS_MIRROR_MASK;
	int ret;

	ret = sc035hgs_read_reg(sc035hgs->client, SC035HGS_REG_FLIP_MIRROR,
				SC035HGS_REG_VALUE_08BIT, &val);
	if (ret)
		return ret;

	if (enable)
		val |= mask;
	else
		val &= ~mask;

	return sc035hgs_write_reg(sc035hgs->client, SC035HGS_REG_FLIP_MIRROR,
				  SC035HGS_REG_VALUE_08BIT, val);
}

static int __sc035hgs_start_stream(struct sc035hgs *sc035hgs)
{
	int ret;

	ret = sc035hgs_write_array(sc035hgs->client, sc035hgs->cur_mode->reg_list);
	if (ret)
		return ret;

	mutex_unlock(&sc035hgs->mutex);
	ret = v4l2_ctrl_handler_setup(&sc035hgs->ctrl_handler);
	mutex_lock(&sc035hgs->mutex);
	if (ret)
		return ret;

	ret = sc035hgs_write_reg(sc035hgs->client, SC035HGS_REG_CTRL_MODE,
				 SC035HGS_REG_VALUE_08BIT, SC035HGS_MODE_STREAMING);
	if (ret)
		return ret;

	/* Post-stream-start OTP/DPC load sequence from Stock P5 4.19 sc035hgs_s_stream */
	usleep_range(10000, 15000);
	ret |= sc035hgs_write_reg(sc035hgs->client, 0x4418, SC035HGS_REG_VALUE_08BIT, 0x08);
	ret |= sc035hgs_write_reg(sc035hgs->client, 0x4419, SC035HGS_REG_VALUE_08BIT, 0x80);

	return ret;
}

static int __sc035hgs_stop_stream(struct sc035hgs *sc035hgs)
{
	return sc035hgs_write_reg(sc035hgs->client, SC035HGS_REG_CTRL_MODE,
				  SC035HGS_REG_VALUE_08BIT, SC035HGS_MODE_SW_STANDBY);
}

static int sc035hgs_s_stream(struct v4l2_subdev *sd, int on)
{
	struct sc035hgs *sc035hgs = to_sc035hgs(sd);
	struct i2c_client *client = sc035hgs->client;
	int ret = 0;

	mutex_lock(&sc035hgs->mutex);
	on = !!on;
	if (on == sc035hgs->streaming)
		goto unlock_and_return;

	if (on) {
		ret = pm_runtime_get_sync(&client->dev);
		if (ret < 0) {
			pm_runtime_put_noidle(&client->dev);
			goto unlock_and_return;
		}

		ret = __sc035hgs_start_stream(sc035hgs);
		if (ret) {
			v4l2_err(sd, "start stream failed while writing regs\n");
			pm_runtime_put(&client->dev);
			goto unlock_and_return;
		}
	} else {
		__sc035hgs_stop_stream(sc035hgs);
		pm_runtime_put(&client->dev);
	}

	sc035hgs->streaming = on;

unlock_and_return:
	mutex_unlock(&sc035hgs->mutex);
	return ret;
}

static int sc035hgs_g_frame_interval(struct v4l2_subdev *sd,
				     struct v4l2_subdev_frame_interval *fi)
{
	struct sc035hgs *sc035hgs = to_sc035hgs(sd);

	fi->interval = sc035hgs->streaming ? sc035hgs->cur_fps : sc035hgs->cur_mode->max_fps;
	return 0;
}

static int sc035hgs_s_power(struct v4l2_subdev *sd, int on)
{
	struct sc035hgs *sc035hgs = to_sc035hgs(sd);
	struct i2c_client *client = sc035hgs->client;
	int ret = 0;

	mutex_lock(&sc035hgs->mutex);
	if (sc035hgs->power_on == !!on)
		goto unlock_and_return;

	if (on) {
		ret = pm_runtime_get_sync(&client->dev);
		if (ret < 0) {
			pm_runtime_put_noidle(&client->dev);
			goto unlock_and_return;
		}
		sc035hgs->power_on = true;
	} else {
		pm_runtime_put(&client->dev);
		sc035hgs->power_on = false;
	}

unlock_and_return:
	mutex_unlock(&sc035hgs->mutex);
	return ret;
}

static inline u32 sc035hgs_cal_delay(u32 cycles)
{
	return DIV_ROUND_UP(cycles, SC035HGS_XVCLK_FREQ / 1000 / 1000);
}

static int __sc035hgs_power_on(struct sc035hgs *sc035hgs)
{
	int ret;
	u32 delay_us;
	struct device *dev = &sc035hgs->client->dev;

	ret = clk_set_rate(sc035hgs->xvclk, SC035HGS_XVCLK_FREQ);
	if (ret < 0)
		dev_warn(dev, "Failed to set xvclk rate (24MHz)\n");

	ret = clk_prepare_enable(sc035hgs->xvclk);
	if (ret < 0)
		return ret;

	ret = regulator_bulk_enable(SC035HGS_NUM_SUPPLIES, sc035hgs->supplies);
	if (ret < 0) {
		clk_disable_unprepare(sc035hgs->xvclk);
		return ret;
	}

	if (!IS_ERR_OR_NULL(sc035hgs->reset_gpio))
		gpiod_set_value_cansleep(sc035hgs->reset_gpio, 0);

	if (!IS_ERR_OR_NULL(sc035hgs->pwdn_gpio))
		gpiod_set_value_cansleep(sc035hgs->pwdn_gpio, 1);

	delay_us = sc035hgs_cal_delay(8192);
	usleep_range(delay_us, delay_us * 2);

	return 0;
}

static void __sc035hgs_power_off(struct sc035hgs *sc035hgs)
{
	if (!IS_ERR_OR_NULL(sc035hgs->pwdn_gpio))
		gpiod_set_value_cansleep(sc035hgs->pwdn_gpio, 0);
	clk_disable_unprepare(sc035hgs->xvclk);
	regulator_bulk_disable(SC035HGS_NUM_SUPPLIES, sc035hgs->supplies);
}

static int sc035hgs_runtime_resume(struct device *dev)
{
	struct v4l2_subdev *sd = i2c_get_clientdata(to_i2c_client(dev));

	return __sc035hgs_power_on(to_sc035hgs(sd));
}

static int sc035hgs_runtime_suspend(struct device *dev)
{
	struct v4l2_subdev *sd = i2c_get_clientdata(to_i2c_client(dev));

	__sc035hgs_power_off(to_sc035hgs(sd));
	return 0;
}

static int sc035hgs_open(struct v4l2_subdev *sd, struct v4l2_subdev_fh *fh)
{
	struct sc035hgs *sc035hgs = to_sc035hgs(sd);
	struct v4l2_mbus_framefmt *try_fmt = v4l2_subdev_get_try_format(sd, fh->state, 0);
	const struct sc035hgs_mode *def_mode = &supported_modes[0];

	mutex_lock(&sc035hgs->mutex);
	try_fmt->width = def_mode->width;
	try_fmt->height = def_mode->height;
	try_fmt->code = PIX_FORMAT;
	try_fmt->field = V4L2_FIELD_NONE;
	mutex_unlock(&sc035hgs->mutex);

	return 0;
}

static int sc035hgs_enum_frame_interval(struct v4l2_subdev *sd,
					struct v4l2_subdev_state *sd_state,
					struct v4l2_subdev_frame_interval_enum *fie)
{
	if (fie->index >= ARRAY_SIZE(supported_modes))
		return -EINVAL;

	fie->code = PIX_FORMAT;
	fie->width = supported_modes[fie->index].width;
	fie->height = supported_modes[fie->index].height;
	fie->interval = supported_modes[fie->index].max_fps;
	return 0;
}

static int sc035hgs_get_mbus_config(struct v4l2_subdev *sd,
				    unsigned int pad_id,
				    struct v4l2_mbus_config *config)
{
	config->type = V4L2_MBUS_CSI2_DPHY;
	config->bus.mipi_csi2.num_data_lanes = SC035HGS_LANES;
	return 0;
}

static const struct dev_pm_ops sc035hgs_pm_ops = {
	SET_RUNTIME_PM_OPS(sc035hgs_runtime_suspend, sc035hgs_runtime_resume, NULL)
};

static const struct v4l2_subdev_internal_ops sc035hgs_internal_ops = {
	.open = sc035hgs_open,
};

static const struct v4l2_subdev_core_ops sc035hgs_core_ops = {
	.s_power = sc035hgs_s_power,
	.ioctl = sc035hgs_ioctl,
};

static const struct v4l2_subdev_video_ops sc035hgs_video_ops = {
	.s_stream = sc035hgs_s_stream,
	.g_frame_interval = sc035hgs_g_frame_interval,
};

static const struct v4l2_subdev_pad_ops sc035hgs_pad_ops = {
	.enum_mbus_code = sc035hgs_enum_mbus_code,
	.enum_frame_size = sc035hgs_enum_frame_sizes,
	.enum_frame_interval = sc035hgs_enum_frame_interval,
	.get_fmt = sc035hgs_get_fmt,
	.set_fmt = sc035hgs_set_fmt,
	.get_mbus_config = sc035hgs_get_mbus_config,
};

static const struct v4l2_subdev_ops sc035hgs_subdev_ops = {
	.core = &sc035hgs_core_ops,
	.video = &sc035hgs_video_ops,
	.pad = &sc035hgs_pad_ops,
};

static void sc035hgs_modify_fps_info(struct sc035hgs *sc035hgs)
{
	const struct sc035hgs_mode *mode = sc035hgs->cur_mode;

	sc035hgs->cur_fps.denominator = mode->max_fps.denominator * mode->vts_def /
					sc035hgs->cur_vts;
}

static int sc035hgs_set_ctrl(struct v4l2_ctrl *ctrl)
{
	struct sc035hgs *sc035hgs = container_of(ctrl->handler, struct sc035hgs, ctrl_handler);
	struct i2c_client *client = sc035hgs->client;
	s64 max;
	int ret = 0;

	if (ctrl->id == V4L2_CID_VBLANK) {
		max = sc035hgs->cur_mode->height + ctrl->val - 6;
		__v4l2_ctrl_modify_range(sc035hgs->exposure,
					 sc035hgs->exposure->minimum, max,
					 sc035hgs->exposure->step,
					 sc035hgs->exposure->default_value);
	}

	if (!pm_runtime_get_if_in_use(&client->dev))
		return 0;

	switch (ctrl->id) {
	case V4L2_CID_EXPOSURE:
		ret = sc035hgs_write_reg(client, SC035HGS_REG_EXPOSURE,
					 SC035HGS_REG_VALUE_16BIT, ctrl->val << 4);
		break;
	case V4L2_CID_ANALOGUE_GAIN:
		ret = sc035hgs_set_ctrl_gain(sc035hgs, ctrl->val);
		break;
	case V4L2_CID_VBLANK:
		ret = sc035hgs_write_reg(client, SC035HGS_REG_VTS,
					 SC035HGS_REG_VALUE_16BIT,
					 ctrl->val + sc035hgs->cur_mode->height);
		if (!ret)
			sc035hgs->cur_vts = ctrl->val + sc035hgs->cur_mode->height;
		sc035hgs_modify_fps_info(sc035hgs);
		break;
	case V4L2_CID_HFLIP:
		ret = sc035hgs_set_flip_mirror(sc035hgs, false, !!ctrl->val);
		break;
	case V4L2_CID_VFLIP:
		ret = sc035hgs_set_flip_mirror(sc035hgs, true, !!ctrl->val);
		break;
	case V4L2_CID_TEST_PATTERN:
		ret = sc035hgs_enable_test_pattern(sc035hgs, ctrl->val);
		break;
	default:
		break;
	}

	pm_runtime_put(&client->dev);
	return ret;
}

static const struct v4l2_ctrl_ops sc035hgs_ctrl_ops = {
	.s_ctrl = sc035hgs_set_ctrl,
};

static int sc035hgs_initialize_controls(struct sc035hgs *sc035hgs)
{
	const struct sc035hgs_mode *mode = sc035hgs->cur_mode;
	struct v4l2_ctrl_handler *handler = &sc035hgs->ctrl_handler;
	struct v4l2_ctrl *ctrl;
	s64 exposure_max, vblank_def;
	u32 h_blank;
	int ret;

	ret = v4l2_ctrl_handler_init(handler, 10);
	if (ret)
		return ret;
	handler->lock = &sc035hgs->mutex;

	ctrl = v4l2_ctrl_new_int_menu(handler, NULL, V4L2_CID_LINK_FREQ,
				      0, 0, link_freq_menu_items);
	if (ctrl)
		ctrl->flags |= V4L2_CTRL_FLAG_READ_ONLY;

	v4l2_ctrl_new_std(handler, NULL, V4L2_CID_PIXEL_RATE,
			  0, SC035HGS_PIXEL_RATE, 1, SC035HGS_PIXEL_RATE);

	h_blank = mode->hts_def - mode->width;
	sc035hgs->hblank = v4l2_ctrl_new_std(handler, NULL, V4L2_CID_HBLANK,
					     h_blank, h_blank, 1, h_blank);
	if (sc035hgs->hblank)
		sc035hgs->hblank->flags |= V4L2_CTRL_FLAG_READ_ONLY;

	vblank_def = mode->vts_def - mode->height;
	sc035hgs->cur_vts = mode->vts_def;
	sc035hgs->vblank = v4l2_ctrl_new_std(handler, &sc035hgs_ctrl_ops,
					     V4L2_CID_VBLANK, vblank_def,
					     SC035HGS_VTS_MAX - mode->height,
					     1, vblank_def);

	exposure_max = mode->vts_def - 6;
	sc035hgs->exposure = v4l2_ctrl_new_std(handler, &sc035hgs_ctrl_ops,
					       V4L2_CID_EXPOSURE, SC035HGS_EXPOSURE_MIN,
					       exposure_max, SC035HGS_EXPOSURE_STEP,
					       mode->exp_def);

	sc035hgs->anal_gain = v4l2_ctrl_new_std(handler, &sc035hgs_ctrl_ops,
						V4L2_CID_ANALOGUE_GAIN, ANALOG_GAIN_MIN,
						ANALOG_GAIN_MAX, ANALOG_GAIN_STEP,
						ANALOG_GAIN_DEFAULT);

	sc035hgs->hflip = v4l2_ctrl_new_std(handler, &sc035hgs_ctrl_ops,
					    V4L2_CID_HFLIP, 0, 1, 1, 0);
	sc035hgs->vflip = v4l2_ctrl_new_std(handler, &sc035hgs_ctrl_ops,
					    V4L2_CID_VFLIP, 0, 1, 1, 0);

	sc035hgs->test_pattern = v4l2_ctrl_new_std_menu_items(handler,
							      &sc035hgs_ctrl_ops,
							      V4L2_CID_TEST_PATTERN,
							      ARRAY_SIZE(sc035hgs_test_pattern_menu) - 1,
							      0, 0, sc035hgs_test_pattern_menu);

	if (handler->error) {
		ret = handler->error;
		v4l2_ctrl_handler_free(handler);
		return ret;
	}

	sc035hgs->subdev.ctrl_handler = handler;
	sc035hgs->cur_fps = mode->max_fps;
	return 0;
}

static int sc035hgs_check_sensor_id(struct sc035hgs *sc035hgs, struct i2c_client *client)
{
	u32 id = 0;
	int ret;

	ret = sc035hgs_read_reg(client, SC035HGS_REG_CHIP_ID, SC035HGS_REG_VALUE_24BIT, &id);
	if (ret) {
		dev_err(&client->dev, "Failed to read sensor id, ret(%d)\n", ret);
		return -ENODEV;
	}

	if (id == CHIP_ID) {
		dev_info(&client->dev, "Detected SC035HGS CHIP ID = 0x%06x (120fps OpenPenOS)\n", id);
		return 0;
	}

	if ((id >> 8) == 0x0031) {
		dev_info(&client->dev, "Detected SC035HGS variant CHIP ID = 0x%06x (120fps OpenPenOS)\n", id);
		return 0;
	}

	dev_err(&client->dev, "Unexpected sensor id(%06x), ret(%d)\n", id, ret);
	return -ENODEV;
}

static int sc035hgs_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct device_node *node = dev->of_node;
	struct sc035hgs *sc035hgs;
	struct v4l2_subdev *sd;
	char facing[2] = { 0 };
	unsigned int i;
	int ret;

	sc035hgs = devm_kzalloc(dev, sizeof(*sc035hgs), GFP_KERNEL);
	if (!sc035hgs)
		return -ENOMEM;

	ret = of_property_read_u32(node, RKMODULE_CAMERA_MODULE_INDEX, &sc035hgs->module_index);
	ret |= of_property_read_string(node, RKMODULE_CAMERA_MODULE_FACING, &sc035hgs->module_facing);
	ret |= of_property_read_string(node, RKMODULE_CAMERA_MODULE_NAME, &sc035hgs->module_name);
	ret |= of_property_read_string(node, RKMODULE_CAMERA_LENS_NAME, &sc035hgs->len_name);
	if (ret)
		return dev_err_probe(dev, -EINVAL, "could not get module information\n");

	sc035hgs->client = client;
	sc035hgs->cur_mode = &supported_modes[0];

	sc035hgs->xvclk = devm_clk_get(dev, "xvclk");
	if (IS_ERR(sc035hgs->xvclk))
		return dev_err_probe(dev, PTR_ERR(sc035hgs->xvclk), "failed to get xvclk\n");

	sc035hgs->reset_gpio = devm_gpiod_get_optional(dev, "reset", GPIOD_OUT_LOW);
	if (IS_ERR(sc035hgs->reset_gpio))
		return PTR_ERR(sc035hgs->reset_gpio);

	sc035hgs->pwdn_gpio = devm_gpiod_get_optional(dev, "pwdn", GPIOD_OUT_LOW);
	if (IS_ERR(sc035hgs->pwdn_gpio))
		return PTR_ERR(sc035hgs->pwdn_gpio);

	for (i = 0; i < SC035HGS_NUM_SUPPLIES; i++)
		sc035hgs->supplies[i].supply = sc035hgs_supply_names[i];

	ret = devm_regulator_bulk_get(dev, SC035HGS_NUM_SUPPLIES, sc035hgs->supplies);
	if (ret)
		return ret;

	mutex_init(&sc035hgs->mutex);

	sd = &sc035hgs->subdev;
	v4l2_i2c_subdev_init(sd, client, &sc035hgs_subdev_ops);

	ret = sc035hgs_initialize_controls(sc035hgs);
	if (ret)
		goto err_destroy_mutex;

	ret = __sc035hgs_power_on(sc035hgs);
	if (ret)
		goto err_free_handler;

	ret = sc035hgs_check_sensor_id(sc035hgs, client);
	if (ret)
		goto err_power_off;

	sd->internal_ops = &sc035hgs_internal_ops;
	sd->flags |= V4L2_SUBDEV_FL_HAS_DEVNODE | V4L2_SUBDEV_FL_HAS_EVENTS;

	sc035hgs->pad.flags = MEDIA_PAD_FL_SOURCE;
	sd->entity.function = MEDIA_ENT_F_CAM_SENSOR;
	ret = media_entity_pads_init(&sd->entity, 1, &sc035hgs->pad);
	if (ret < 0)
		goto err_power_off;

	facing[0] = (strcmp(sc035hgs->module_facing, "back") == 0) ? 'b' : 'f';
	snprintf(sd->name, sizeof(sd->name), "m%02d_%s_%s %s",
		 sc035hgs->module_index, facing, SC035HGS_SUBDEV_NAME, dev_name(sd->dev));

	ret = v4l2_async_register_subdev_sensor(sd);
	if (ret)
		goto err_clean_entity;

	pm_runtime_set_active(dev);
	pm_runtime_enable(dev);
	pm_runtime_idle(dev);

	return 0;

err_clean_entity:
	media_entity_cleanup(&sd->entity);
err_power_off:
	__sc035hgs_power_off(sc035hgs);
err_free_handler:
	v4l2_ctrl_handler_free(&sc035hgs->ctrl_handler);
err_destroy_mutex:
	mutex_destroy(&sc035hgs->mutex);
	return ret;
}

static void sc035hgs_remove(struct i2c_client *client)
{
	struct v4l2_subdev *sd = i2c_get_clientdata(client);
	struct sc035hgs *sc035hgs = to_sc035hgs(sd);

	v4l2_async_unregister_subdev(sd);
	media_entity_cleanup(&sd->entity);
	v4l2_ctrl_handler_free(&sc035hgs->ctrl_handler);
	mutex_destroy(&sc035hgs->mutex);

	pm_runtime_disable(&client->dev);
	if (!pm_runtime_status_suspended(&client->dev))
		__sc035hgs_power_off(sc035hgs);
	pm_runtime_set_suspended(&client->dev);
}

static const struct of_device_id sc035hgs_of_match[] = {
	{ .compatible = "smartsens,sc035hgs" },
	{ }
};
MODULE_DEVICE_TABLE(of, sc035hgs_of_match);

static const struct i2c_device_id sc035hgs_match_id[] = {
	{ "sc035hgs_p5", 0 },
	{ }
};
MODULE_DEVICE_TABLE(i2c, sc035hgs_match_id);

static struct i2c_driver sc035hgs_p5_i2c_driver = {
	.driver = {
		.name = SC035HGS_DRV_NAME,
		.pm = &sc035hgs_pm_ops,
		.of_match_table = sc035hgs_of_match,
	},
	.probe_new = sc035hgs_probe,
	.remove = sc035hgs_remove,
	.id_table = sc035hgs_match_id,
};
module_i2c_driver(sc035hgs_p5_i2c_driver);

MODULE_DESCRIPTION("SmartSens SC035HGS 120fps Global-Shutter Sensor Driver for Youdao P5");
MODULE_LICENSE("GPL");
