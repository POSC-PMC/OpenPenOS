// SPDX-License-Identifier: GPL-2.0
/*
 * Awinic AW8680X Pen-Tip Force MCU Safe Runtime Driver for Youdao P5
 *
 * Keeps factory calibration inside AW8680X internal flash untouched (never
 * issues REG_STAY_UBOOT or flash erase commands). Releases reset and holds
 * wake active so AW8680X runs its Flash App and asserts GPIO0_PA0 when pressed.
 */

#include <linux/delay.h>
#include <linux/device.h>
#include <linux/gpio/consumer.h>
#include <linux/i2c.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/slab.h>

#define AW8680X_DRV_NAME	"aw8680x_p5"
#define AW8680X_REG_FW_VER	0x00
#define AW8680X_REG_KEY_DATA	0x12
#define AW8680X_RESET_HOLD_US	250
#define AW8680X_BOOT_WAIT_MS	30

struct aw8680x_p5 {
	struct i2c_client *client;
	struct gpio_desc *reset_gpio;
	struct gpio_desc *wake_gpio;
	struct mutex lock;
};

static void aw8680x_p5_hw_reset(struct aw8680x_p5 *aw)
{
	if (!IS_ERR_OR_NULL(aw->wake_gpio))
		gpiod_set_value_cansleep(aw->wake_gpio, 1);

	if (!IS_ERR_OR_NULL(aw->reset_gpio)) {
		gpiod_set_value_cansleep(aw->reset_gpio, 1);
		usleep_range(AW8680X_RESET_HOLD_US, AW8680X_RESET_HOLD_US + 100);
		gpiod_set_value_cansleep(aw->reset_gpio, 0);
	}

	msleep(AW8680X_BOOT_WAIT_MS);
}

static int aw8680x_p5_read_bytes(struct aw8680x_p5 *aw, u8 reg, u8 *buf, size_t len)
{
	struct i2c_msg msgs[2] = {
		{
			.addr = aw->client->addr,
			.flags = 0,
			.len = 1,
			.buf = &reg,
		},
		{
			.addr = aw->client->addr,
			.flags = I2C_M_RD,
			.len = len,
			.buf = buf,
		},
	};
	int ret;

	mutex_lock(&aw->lock);
	if (!IS_ERR_OR_NULL(aw->wake_gpio))
		gpiod_set_value_cansleep(aw->wake_gpio, 1);
	ret = i2c_transfer(aw->client->adapter, msgs, ARRAY_SIZE(msgs));
	mutex_unlock(&aw->lock);

	return (ret == ARRAY_SIZE(msgs)) ? 0 : (ret < 0 ? ret : -EIO);
}

static ssize_t key_data_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct aw8680x_p5 *aw = dev_get_drvdata(dev);
	u8 val = 0;
	int ret;

	ret = aw8680x_p5_read_bytes(aw, AW8680X_REG_KEY_DATA, &val, 1);
	if (ret)
		return ret;

	return sysfs_emit(buf, "0x%02x\n", val);
}
static DEVICE_ATTR_RO(key_data);

static ssize_t fw_ver_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct aw8680x_p5 *aw = dev_get_drvdata(dev);
	u8 ver[4] = { 0 };
	int ret;

	ret = aw8680x_p5_read_bytes(aw, AW8680X_REG_FW_VER, ver, sizeof(ver));
	if (ret)
		return ret;

	return sysfs_emit(buf, "0x%02x%02x%02x%02x\n", ver[0], ver[1], ver[2], ver[3]);
}
static DEVICE_ATTR_RO(fw_ver);

static ssize_t reset_store(struct device *dev, struct device_attribute *attr,
			   const char *buf, size_t count)
{
	struct aw8680x_p5 *aw = dev_get_drvdata(dev);
	unsigned int val = 0;

	if (kstrtouint(buf, 0, &val) || !val)
		return -EINVAL;

	mutex_lock(&aw->lock);
	aw8680x_p5_hw_reset(aw);
	mutex_unlock(&aw->lock);

	return count;
}
static DEVICE_ATTR_WO(reset);

static struct attribute *aw8680x_p5_attrs[] = {
	&dev_attr_key_data.attr,
	&dev_attr_fw_ver.attr,
	&dev_attr_reset.attr,
	NULL,
};
ATTRIBUTE_GROUPS(aw8680x_p5);

static int aw8680x_p5_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct aw8680x_p5 *aw;
	u8 ver[4] = { 0 };
	int ret;

	aw = devm_kzalloc(dev, sizeof(*aw), GFP_KERNEL);
	if (!aw)
		return -ENOMEM;

	aw->client = client;
	mutex_init(&aw->lock);
	i2c_set_clientdata(client, aw);

	aw->reset_gpio = devm_gpiod_get_optional(dev, "reset", GPIOD_OUT_HIGH);
	if (IS_ERR(aw->reset_gpio))
		return dev_err_probe(dev, PTR_ERR(aw->reset_gpio), "failed to get reset gpio\n");

	aw->wake_gpio = devm_gpiod_get_optional(dev, "wake", GPIOD_OUT_HIGH);
	if (IS_ERR(aw->wake_gpio))
		return dev_err_probe(dev, PTR_ERR(aw->wake_gpio), "failed to get wake gpio\n");

	mutex_lock(&aw->lock);
	aw8680x_p5_hw_reset(aw);
	mutex_unlock(&aw->lock);

	ret = aw8680x_p5_read_bytes(aw, AW8680X_REG_FW_VER, ver, sizeof(ver));
	if (ret)
		dev_warn(dev, "AW8680X initialized GPIOs; fw_ver read returned %d\n", ret);
	else
		dev_info(dev, "AW8680X initialized safely (fw_ver=0x%02x%02x%02x%02x)\n",
			 ver[0], ver[1], ver[2], ver[3]);

	return 0;
}

static void aw8680x_p5_remove(struct i2c_client *client)
{
	struct aw8680x_p5 *aw = i2c_get_clientdata(client);

	mutex_destroy(&aw->lock);
}

static const struct of_device_id aw8680x_p5_of_match[] = {
	{ .compatible = "awinic,aw8680x" },
	{ }
};
MODULE_DEVICE_TABLE(of, aw8680x_p5_of_match);

static const struct i2c_device_id aw8680x_p5_id[] = {
	{ "aw8680x_p5", 0 },
	{ }
};
MODULE_DEVICE_TABLE(i2c, aw8680x_p5_id);

static struct i2c_driver aw8680x_p5_driver = {
	.driver = {
		.name = AW8680X_DRV_NAME,
		.of_match_table = aw8680x_p5_of_match,
		.dev_groups = aw8680x_p5_groups,
	},
	.probe_new = aw8680x_p5_probe,
	.remove = aw8680x_p5_remove,
	.id_table = aw8680x_p5_id,
};
module_i2c_driver(aw8680x_p5_driver);

MODULE_DESCRIPTION("Safe Runtime Driver for Awinic AW8680X Pen-Tip MCU on Youdao P5");
MODULE_LICENSE("GPL");
