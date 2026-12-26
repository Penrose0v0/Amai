//! 命令行选项：`--名称 值`，外加几个不带值的开关。

use std::collections::HashMap;
use std::path::PathBuf;
use std::str::FromStr;

use crate::ProbeError;

pub struct Options(HashMap<String, String>);

impl Options {
    /// `switches` 是不带值的选项。
    pub fn parse(arguments: impl IntoIterator<Item = String>, switches: &[&str]) -> Result<Self, ProbeError> {
        let mut values = HashMap::new();
        let mut arguments = arguments.into_iter();
        while let Some(argument) = arguments.next() {
            let Some(name) = argument.strip_prefix("--") else {
                return Err(ProbeError::new(format!("unexpected argument {argument}")));
            };
            let value = if switches.contains(&name) {
                "1".to_owned()
            } else {
                arguments.next().ok_or_else(|| ProbeError::new(format!("--{name} needs a value")))?
            };
            values.insert(name.to_owned(), value);
        }
        Ok(Self(values))
    }

    pub fn is_on(&self, switch: &str) -> bool {
        self.0.contains_key(switch)
    }

    pub fn text(&self, name: &str) -> Option<&str> {
        self.0.get(name).map(String::as_str)
    }

    pub fn required(&self, name: &str) -> Result<&str, ProbeError> {
        self.text(name).ok_or_else(|| ProbeError::new(format!("--{name} is required")))
    }

    pub fn path(&self, name: &str) -> Result<PathBuf, ProbeError> {
        Ok(self.required(name)?.into())
    }

    pub fn number<T: FromStr>(&self, name: &str) -> Result<T, ProbeError> {
        parse(name, self.required(name)?)
    }

    pub fn number_or<T: FromStr>(&self, name: &str, fallback: T) -> Result<T, ProbeError> {
        self.text(name).map_or(Ok(fallback), |text| parse(name, text))
    }
}

fn parse<T: FromStr>(name: &str, text: &str) -> Result<T, ProbeError> {
    text.parse().map_err(|_| ProbeError::new(format!("--{name} is not a valid number")))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn options(arguments: &[&str]) -> Result<Options, ProbeError> {
        Options::parse(arguments.iter().map(ToString::to_string), &["no-wait"])
    }

    #[test]
    fn values_switches_and_mistakes() {
        let parsed = options(&["--through", "12", "--no-wait", "--base", "1.5"]).unwrap();
        assert_eq!(parsed.number::<u64>("through").unwrap(), 12);
        assert!((parsed.number::<f64>("base").unwrap() - 1.5).abs() < f64::EPSILON);
        assert!(parsed.is_on("no-wait"));
        assert_eq!(parsed.number_or("images-every", 5u64).unwrap(), 5);

        assert_eq!(options(&["12"]).err().unwrap().to_string(), "unexpected argument 12");
        assert_eq!(options(&["--dir"]).err().unwrap().to_string(), "--dir needs a value");
        assert_eq!(parsed.required("dir").unwrap_err().to_string(), "--dir is required");
        assert_eq!(parsed.number::<u64>("base").unwrap_err().to_string(), "--base is not a valid number");
    }
}
